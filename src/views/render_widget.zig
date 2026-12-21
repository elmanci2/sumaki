//! Aviso flotante del render de video en la esquina de la ventana (RenderStatusView.swift / RenderWidget).
const std = @import("std");
const dvui = @import("dvui");
const kit = @import("../ui/kit.zig");
const T = @import("../ui/theme.zig");
const center = @import("../video/render_center.zig");
const native = @import("../platform/native.zig");
const studio_view = @import("studio.zig");

const Rect = dvui.Rect;

fn title(p: center.Phase) []const u8 {
    return switch (p) {
        .mixing => "Mezclando audio…",
        .rendering => "Renderizando video…",
        .saving => "Guardando video…",
        .done => "Video listo",
        .failed => "No se pudo crear el video",
    };
}

fn icon(p: center.Phase) []const u8 {
    return switch (p) {
        .done => "circle-check-fill",
        .failed => "octagon-x-fill",
        else => "film",
    };
}

fn color(p: center.Phase) dvui.Color {
    return switch (p) {
        .done => T.create,
        .failed => T.danger,
        else => T.accent,
    };
}

pub fn view() void {
    const job = center.job orelse return;
    if (center.isRunning()) dvui.refresh(null, @src(), null);
    const win = dvui.windowRectPixels();
    // Esquina inferior derecha, a 16 de los bordes. En dvui, `from_gravity` 0 deja el punto
    // en el borde derecho/inferior del aviso (se resta todo su tamaño).
    const s = dvui.windowNaturalScale();
    var fw: dvui.FloatingWidget = undefined;
    fw.init(@src(), .{ .from = .{ .x = win.x + win.w - 16 * s, .y = win.y + win.h - 16 * s }, .from_gravity_x = 0, .from_gravity_y = 0 }, .{ .min_size_content = .{ .w = 300, .h = 10 } });
    defer fw.deinit();
    var card = kit.vstack(@src(), .{ .expand = .both, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(10), .border = Rect.all(1), .color_border = T.divider, .padding = Rect.all(14), .min_size_content = .{ .w = 272, .h = 10 } });
    defer card.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.icon(@src(), icon(job.phase), 18, color(job.phase), .{ .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        {
            var v = kit.vstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
            defer v.deinit();
            kit.text(@src(), title(job.phase), 13, .semibold, T.text_primary, .{});
            kit.gap(@src(), 1, 1);
            kit.text(@src(), job.title, 12, .regular, T.text_muted, .{});
        }
        if (!center.isRunning()) {
            kit.gap(@src(), 4, 1);
            if (kit.iconButton(@src(), "x", 12, T.text_muted, .{ .gravity_y = 0.5 })) center.dismiss();
        }
    }
    if (center.isRunning()) {
        kit.gap(@src(), 1, 10);
        {
            var row = kit.hstack(@src(), .{ .expand = .horizontal });
            defer row.deinit();
            const p = center.progress();
            kit.progressBar(@src(), p, 1, T.accent, 4, .{ .expand = .horizontal, .gravity_y = 0.5 });
            kit.gap(@src(), 8, 1);
            kit.text(@src(), kit.fmt("{d} %", .{@as(i64, @intFromFloat(p * 100))}), 12, .medium, T.text_muted, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 38, .h = 1 } });
        }
        kit.gap(@src(), 1, 10);
        if (kit.button(@src(), .compact, "Detener", .{ .icon = "square-fill" }, .{})) center.cancel();
    } else switch (job.phase) {
        .failed => |msg| {
            kit.gap(@src(), 1, 10);
            kit.paragraph(@src(), msg, 12, .regular, T.danger, .{});
        },
        .done => |saved| {
            kit.gap(@src(), 1, 10);
            if (saved) |path| {
                kit.text(@src(), kit.fmt("Carpeta «{s}»: video, audio y miniatura", .{std.fs.path.basename(path)}), 12, .regular, T.text_muted, .{});
                kit.gap(@src(), 1, 10);
                if (kit.button(@src(), .compact, "Mostrar en Finder", .{ .icon = "folder" }, .{})) native.reveal(kit.frameAlloc(), path);
            } else {
                kit.paragraph(@src(), "Está en la pestaña Video. Elige una carpeta en Ajustes → Export para guardarlos ahí.", 12, .regular, T.text_muted, .{});
            }
        },
        else => {},
    }
}
