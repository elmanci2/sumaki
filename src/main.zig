//! Sumaki: estudio de guiones de roleplay ASMR (voz, sonido, video). Port en Zig + DVUI de la app Swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("ui/theme.zig");
const kit = @import("ui/kit.zig");
const app = @import("app.zig");
const store = @import("core/store.zig");
const root = @import("views/root.zig");
const assets = @import("assets");
const platform = @import("platform/window.zig");
const jobs = @import("jobs.zig");
const audio = @import("audio.zig");

pub const dvui_app: dvui.App = .{
    .config = .{ .options = .{
        .size = .{ .w = 1280, .h = 820 },
        .min_size = .{ .w = 900, .h = 600 },
        .title = "Sumaki",
        .icon = assets.logo_png,
        // Oculta hasta tener el primer frame (si no, se ve un destello con la barra de título normal).
        .hidden = true,
    } },
    .frameFn = frame,
    .initFn = init,
    .deinitFn = deinit,
};
pub const main = dvui.App.main;
pub const panic = dvui.App.panic;
pub const std_options: std.Options = .{ .logFn = dvui.App.logFn };

var gpa_state: std.heap.GeneralPurposeAllocator(.{}) = .init;

fn init(win: *dvui.Window) !void {
    const gpa = gpa_state.allocator();
    win.themeSet(T.dvuiTheme());
    platform.setup(win);
    @import("platform/native.zig").setup();
    @import("platform/emoji.zig").setup();
    @import("platform/signals.zig").setup(win);
    jobs.init(gpa, win);
    audio.init(gpa);
    kit.initIcons(gpa);
    kit.setFieldAllocator(gpa);
    app.state = .{ .gpa = gpa, .lib = .init(gpa), .prefs = .init(gpa) };
    app.state.prefs.load();
    app.state.lib.load() catch |e| std.log.err("no se pudo leer la biblioteca: {}", .{e});
}

fn deinit() void {
    app.state.lib.save() catch {};
    app.state.prefs.save();
}

fn frame() !dvui.App.Result {
    if (@import("platform/signals.zig").quitRequested()) return .close;
    platform.beginFrame();
    defer platform.endFrame();
    jobs.drain();
    kit.beginFrame();
    @import("views/publish.zig").beginFrame();
    @import("platform/native.zig").beginFrame();
    root.frame();
    @import("platform/native.zig").endFrame();
    @import("views/publish.zig").endFrame();
    app.state.lib.autosave();
    app.state.prefs.save();
    return .ok;
}
