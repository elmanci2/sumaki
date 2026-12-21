//! Barra lateral: logo, nuevo proyecto, buscar, lista de proyectos con su avance y ajustes. ProjectSidebar.swift.
const std = @import("std");
const dvui = @import("dvui");
const assets = @import("assets");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const root = @import("root.zig");

const Rect = dvui.Rect;

pub fn view() void {
    const s = &app.state;
    var panel = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .vertical,
        .min_size_content = .{ .w = 248, .h = 100 },
        .max_size_content = .width(248),
        .background = true,
        .color_fill = T.content,
        .corner_radius = Rect.all(T.panel_radius),
        .padding = .{},
        .margin = .{},
    });
    defer panel.deinit();

    // Logo + nombre
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 18, .y = 18, .w = 18, .h = 14 } });
        defer row.deinit();
        _ = dvui.image(@src(), .{ .source = .{ .imageFile = .{ .bytes = assets.logo_png, .name = "logo" } } }, .{
            .min_size_content = .{ .w = 30, .h = 30 },
            .max_size_content = .size(.{ .w = 30, .h = 30 }),
            .corner_radius = Rect.all(8),
            .gravity_y = 0.5,
            .background = false,
        });
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "Sumaki", 17, .bold, T.text_primary, .{ .gravity_y = 0.5 });
    }

    {
        var pad = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 14, .w = 14 } });
        defer pad.deinit();
        if (kit.primary(@src(), "Nuevo proyecto", .{ .icon = "plus", .full = true })) s.modal = .new_project;
    }

    // Buscar
    {
        var pad = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 14, .y = 12, .w = 14 } });
        defer pad.deinit();
        var field = kit.hstack(@src(), .{
            .expand = .horizontal,
            .background = true,
            .color_fill = T.surface,
            .corner_radius = Rect.all(8),
            .padding = .{ .x = 12, .w = 6 },
            .min_size_content = .{ .w = 10, .h = 34 },
        });
        defer field.deinit();
        kit.icon(@src(), "search", 13, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 7, 1);
        var te = kit.textField(@src(), &s.search, "Buscar proyecto", 13, .{
            .color_fill = T.surface,
            .padding = .{ .y = 7, .h = 7 },
            .corner_radius = .{},
            .gravity_y = 0.5,
        });
        te.deinit();
    }

    kit.sectionLabel(@src(), "Proyectos", .{ .margin = .{ .x = 20, .y = 18, .h = 6 } });

    // Lista
    {
        var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .hide }, .{ .expand = .both, .background = false });
        defer scroll.deinit();
        var list = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 8, .w = 8 } });
        defer list.deinit();
        const projects = s.sortedProjects(kit.frameAlloc()) catch return;
        const query = std.mem.trim(u8, s.search.items, " ");
        var shown: usize = 0;
        for (projects, 0..) |p, i| {
            if (query.len > 0 and !containsInsensitive(p.name, query)) continue;
            shown += 1;
            projectRow(p, i);
        }
        if (shown == 0) {
            kit.text(@src(), if (projects.len == 0) "Aún no hay proyectos." else "Sin resultados.", 13, .regular, T.text_muted, .{ .gravity_x = 0.5, .margin = .{ .y = 20 } });
        }
    }

    kit.divider(@src(), .{});
    // Ajustes
    {
        var pad = kit.vstack(@src(), .{ .expand = .horizontal, .padding = Rect.all(8) });
        defer pad.deinit();
        var b = kit.pressable(@src(), .{
            .expand = .horizontal,
            .background = true,
            .color_fill = T.clear,
            .color_fill_hover = T.surface,
            .color_fill_press = T.selected,
            .corner_radius = Rect.all(10),
            .padding = .{ .x = 8, .w = 8 },
            .min_size_content = .{ .w = 10, .h = 40 },
        });
        defer b.deinit();
        if (b.clicked()) s.modal = .settings;
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
        defer row.deinit();
        kit.iconTile(@src(), "settings", T.text_muted, 26, .{});
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "Ajustes", 13, .medium, T.text_primary, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        kit.shortcutLabel(@src(), ",", T.text_muted, .{});
    }

    deleteConfirmation();
}

fn projectRow(p: *model.Project, index: usize) void {
    const s = &app.state;
    const is_selected = if (s.selected) |sel| std.mem.eql(u8, sel, p.id) else false;
    var b = kit.pressable(@src(), .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = if (is_selected) T.active_fill else T.clear,
        .color_fill_hover = if (is_selected) T.active_fill else T.surface,
        .color_fill_press = if (is_selected) T.active_fill else T.selected,
        .corner_radius = Rect.all(10),
        .padding = .{ .x = 8, .y = 7, .w = 8, .h = 7 },
        .margin = .{ .h = 2 },
    });
    defer b.deinit();
    if (b.clicked()) s.select(p.id);

    // Menú contextual: eliminar.
    var ctx = dvui.context(@src(), .{ .rect = b.data().borderRectScale().r }, .{});
    if (ctx.activePoint()) |point| {
        var fm = dvui.floatingMenu(@src(), .{ .from = dvui.Rect.Natural.fromPoint(point) }, .{});
        defer fm.deinit();
        if (menuItem(@src(), "trash-2", "Eliminar proyecto", T.danger)) {
            if (s.pending_delete) |old| s.gpa.free(old);
            s.pending_delete = s.gpa.dupe(u8, p.id) catch null;
            fm.close();
        }
    }
    ctx.deinit();

    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    var ib: [16]u8 = undefined;
    kit.textTile(@src(), p.initials(&ib), T.project_palette[p.colorIndex()], 34, .{});
    kit.gap(@src(), 10, 1);
    {
        var v = kit.vstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
        defer v.deinit();
        kit.text(@src(), p.name, 13, .semibold, T.text_primary, .{});
        kit.gap(@src(), 1, 4);
        root.stepDots(@src(), root.storyProgress(p.mainStory()), index);
    }
    const versions = p.versionCount();
    if (versions > 0) {
        var vr = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer vr.deinit();
        kit.text(@src(), kit.fmt("{d} ", .{versions + 1}), 10, .semibold, T.text_muted, .{ .gravity_y = 0.5 });
        kit.icon(@src(), "globe", 10, T.text_muted, .{ .gravity_y = 0.5 });
    }
}

/// Opción de menú con icono.
pub fn menuItem(src: std.builtin.SourceLocation, icon_name: ?[]const u8, label: []const u8, color: dvui.Color) bool {
    var mi = dvui.menuItem(src, .{}, .{ .expand = .horizontal, .padding = .{ .x = 10, .y = 6, .w = 14, .h = 6 }, .corner_radius = Rect.all(6), .color_fill_hover = T.hover });
    defer mi.deinit();
    var row = kit.hstack(@src(), .{});
    defer row.deinit();
    if (icon_name) |ic| {
        kit.icon(@src(), ic, 13, color, .{});
        kit.gap(@src(), 8, 1);
    }
    kit.text(@src(), label, 13, .regular, color, .{ .gravity_y = 0.5 });
    return mi.activeRect() != null;
}

fn deleteConfirmation() void {
    const s = &app.state;
    const id = s.pending_delete orelse return;
    const p = s.library().findProject(id) orelse {
        s.gpa.free(id);
        s.pending_delete = null;
        return;
    };
    const modals = @import("modals.zig");
    switch (modals.confirm(@src(), kit.fmt("¿Eliminar «{s}»?", .{p.name}), "Se borran el guion, sus versiones, el audio, el sonido y el video. No se puede deshacer.", "Eliminar proyecto")) {
        .none => {},
        .cancel => {
            s.gpa.free(id);
            s.pending_delete = null;
        },
        .confirm => {
            s.deleteProject(id);
            s.gpa.free(id);
            s.pending_delete = null;
        },
    }
}

fn containsInsensitive(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}
