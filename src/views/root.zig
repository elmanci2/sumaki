//! Ventana: lienzo gris con dos paneles blancos (barra lateral + proyecto o inicio). RootView.swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const store = @import("../core/store.zig");
const sidebar = @import("sidebar.zig");
const project_view = @import("project.zig");
const modals = @import("modals.zig");
const platform = @import("../platform/window.zig");

const Rect = dvui.Rect;

pub fn frame() void {
    const s = &app.state;
    var root = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .color_fill = T.canvas, .padding = .{}, .margin = .{} });
    defer root.deinit();

    titleBar();

    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .padding = .{ .x = 10, .w = 10, .h = 10 }, .margin = .{} });
    if (s.shows_sidebar) {
        sidebar.view();
        kit.gap(@src(), 10, 1);
    }
    {
        var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = T.content,
            .corner_radius = Rect.all(T.panel_radius),
            .padding = .{},
            .margin = .{},
        });
        defer panel.deinit();
        if (s.selectedProject()) |p| {
            project_view.view(p);
        } else {
            home();
        }
    }
    row.deinit();

    @import("render_widget.zig").view();
    modals.view();
    shortcuts();
}

/// Franja superior: mostrar/ocultar la barra lateral (los semáforos quedan a la izquierda).
fn titleBar() void {
    const s = &app.state;
    var bar = kit.hstack(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 10, .h = 36 }, .max_size_content = .height(36) });
    defer bar.deinit();
    kit.gap(@src(), titleBarInset(), 1);
    var b = kit.pressable(@src(), .{ .min_size_content = .{ .w = 30, .h = 24 }, .gravity_y = 0.5, .corner_radius = Rect.all(6), .background = true, .color_fill = T.clear, .color_fill_hover = T.hover });
    kit.icon(@src(), "panel-left", 15, T.text_muted, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    if (b.clicked()) s.shows_sidebar = !s.shows_sidebar;
    platform.markNoDrag(b.data().borderRectScale().r.toNatural());
    kit.tooltip(@src(), b.data(), if (s.shows_sidebar) "Ocultar proyectos (⌃⌘S)" else "Mostrar proyectos (⌃⌘S)");
    b.deinit();
}

/// Hueco para los semáforos de macOS (la barra de título del sistema es transparente).
fn titleBarInset() f32 {
    return if (platform.traffic_lights_inset > 0) platform.traffic_lights_inset else 10;
}

fn shortcuts() void {
    const s = &app.state;
    for (dvui.events()) |*e| {
        if (e.handled) continue;
        if (e.evt != .key) continue;
        const k = e.evt.key;
        if (k.action != .down) continue;
        const cmd = k.mod.command();
        if (cmd and k.code == .n and s.modal == .none) {
            s.modal = .new_project;
            e.handled = true;
        } else if (cmd and k.code == .comma) {
            s.modal = .settings;
            e.handled = true;
        } else if (cmd and k.mod.control() and k.code == .s) {
            s.shows_sidebar = !s.shows_sidebar;
            e.handled = true;
        } else if (k.code == .escape and s.modal != .none) {
            s.modal = .none;
            e.handled = true;
        }
    }
}

// MARK: - Inicio

fn home() void {
    const s = &app.state;
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both, .background = false });
    defer scroll.deinit();

    var outer = kit.vstack(@src(), .{ .expand = .horizontal });
    defer outer.deinit();
    var v = kit.vstack(@src(), .{ .expand = .horizontal, .max_size_content = .width(1100 - 64), .gravity_x = 0.5, .padding = Rect.all(32) });
    defer v.deinit();

    kit.text(@src(), "Tu estudio de ASMR", 30, .bold, T.text_primary, .{});
    kit.gap(@src(), 1, 8);
    kit.text(@src(), "Del guion al video publicado, paso a paso.", 15, .regular, T.text_muted, .{});
    kit.gap(@src(), 1, 28);

    {
        var c = kit.card(@src(), .{ .padding = Rect.all(18) });
        defer c.deinit();
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .{}, .margin = .{} });
        defer row.deinit();
        for (app.Step.all, 0..) |step, i| {
            if (i > 0) {
                var chev = kit.hstack(@src(), .{ .id_extra = i, .min_size_content = .{ .w = 30, .h = 30 }, .max_size_content = .width(30) });
                kit.icon(@src(), "chevron-right", 12, T.field_border, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
                chev.deinit();
            }
            var col = kit.vstack(@src(), .{ .id_extra = i, .expand = .horizontal });
            defer col.deinit();
            kit.iconTile(@src(), step.icon(), step.color(), 30, .{});
            kit.gap(@src(), 1, 8);
            kit.text(@src(), step.title(), 13, .semibold, T.text_primary, .{});
            kit.gap(@src(), 1, 8);
            kit.paragraph(@src(), step.homeDetail(), 11, .regular, T.text_muted, .{});
        }
    }
    kit.gap(@src(), 1, 28);

    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.sectionLabel(@src(), "Recientes", .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        if (kit.primary(@src(), "Nuevo proyecto", .{ .icon = "plus" })) s.modal = .new_project;
    }
    kit.gap(@src(), 1, 28);

    const projects = s.sortedProjects(kit.frameAlloc()) catch return;
    if (projects.len == 0) {
        var c = kit.card(@src(), .{ .min_size_content = .{ .w = 10, .h = 320 } });
        defer c.deinit();
        if (kit.emptyState(@src(), "sparkles", T.accent, "Empieza tu primer roleplay", "Crea un proyecto, deja que la IA escriba el guion y luego dale voz, sonido y video.", "Crear proyecto", .{})) s.modal = .new_project;
        return;
    }

    // Rejilla adaptable: columnas de 240…340 px, separadas 14 px.
    const width = v.data().contentRect().w;
    const cols: usize = @max(1, @as(usize, @intFromFloat(@floor((width + 14) / (240 + 14)))));
    var i: usize = 0;
    while (i < projects.len) : (i += cols) {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .id_extra = i, .expand = .horizontal, .padding = .{}, .margin = .{ .h = 14 } });
        defer row.deinit();
        for (0..cols) |c| {
            var cell = kit.vstack(@src(), .{ .id_extra = c, .expand = .both, .margin = .{ .w = if (c + 1 < cols) 14 else 0 } });
            defer cell.deinit();
            if (i + c < projects.len) projectCard(projects[i + c], i + c);
        }
    }
}

fn projectCard(p: *model.Project, index: usize) void {
    const s = &app.state;
    var b = kit.pressable(@src(), .{
        .id_extra = index,
        .expand = .both,
        .background = true,
        .color_fill = T.surface,
        .color_fill_hover = T.surface_strong,
        .color_fill_press = T.selected,
        .corner_radius = Rect.all(T.card_radius),
        .padding = Rect.all(16),
    });
    defer b.deinit();
    if (b.clicked()) s.select(p.id);

    var v = kit.vstack(@src(), .{ .expand = .horizontal });
    defer v.deinit();
    {
        var top = kit.hstack(@src(), .{ .expand = .horizontal });
        defer top.deinit();
        var ib: [16]u8 = undefined;
        kit.textTile(@src(), p.initials(&ib), T.project_palette[p.colorIndex()], 40, .{ .gravity_y = 0 });
        kit.spacer(@src());
        var db: [64]u8 = undefined;
        kit.text(@src(), app.relativeDate(&db, p.updatedAt), 11, .regular, T.text_muted, .{ .gravity_y = 0 });
    }
    kit.gap(@src(), 1, 12);
    kit.text(@src(), p.name, 15, .semibold, T.text_primary, .{});
    kit.gap(@src(), 1, 4);
    const story = p.mainStory();
    const subtitle = if (story) |st| st.displayTitle() else if (p.summary.len == 0) "Sin guion todavía" else p.summary;
    {
        // Dos líneas reservadas, como `.lineLimit(2, reservesSpace: true)`.
        var sub = kit.vstack(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 10, .h = 30 }, .max_size_content = .height(30) });
        defer sub.deinit();
        kit.paragraph(@src(), subtitle, 12, .regular, T.text_muted, .{});
    }
    kit.gap(@src(), 1, 12);
    stepDots(@src(), storyProgress(story), index);
}

/// Avance del guion (null = sin guion).
pub fn storyProgress(story: ?*model.Story) ?model.Progress {
    const st = story orelse return null;
    const a = kit.frameAlloc();
    return model.progress(a, st, store.videoExists(a, st.videoFileName)) catch null;
}

/// Cinco rayitas: los pasos hechos se pintan con su color.
pub fn stepDots(src: std.builtin.SourceLocation, progress: ?model.Progress, id: usize) void {
    var row = kit.hstack(src, .{ .id_extra = id });
    defer row.deinit();
    for (app.Step.all, 0..) |step, i| {
        var buf: [32]u8 = undefined;
        const done = step.status(progress, &buf).done;
        var d = dvui.box(@src(), .{}, .{
            .id_extra = i,
            .background = true,
            .color_fill = if (done) step.color() else T.surface_strong,
            .corner_radius = Rect.all(2),
            .min_size_content = .{ .w = 14, .h = 4 },
            .max_size_content = .size(.{ .w = 14, .h = 4 }),
            .margin = .{ .w = 3 },
            .padding = .{},
            .gravity_y = 0.5,
        });
        d.deinit();
    }
    if (progress == null) kit.text(@src(), "Sin guion", 10, .regular, T.text_muted, .{ .gravity_y = 0.5, .margin = .{ .x = 3 } });
}
