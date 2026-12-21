//! Ventanas modales dentro de la ventana (ModalOverlay.swift) y el modal de nuevo proyecto.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const settings = @import("settings.zig");
const generate = @import("generate.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;

pub fn view() void {
    const s = &app.state;
    if (s.modal != .settings) settings.closed();
    if (s.modal != .generate) generate.closed();
    switch (s.modal) {
        .none => {},
        .new_project => newProject(),
        .settings => settings.modal(),
        .generate => generate.modal(),
    }
}

/// Fondo oscurecido + tarjeta blanca centrada. Cerrar con clic fuera.
pub const Overlay = struct {
    fw: *dvui.FloatingWidget,
    card: *dvui.BoxWidget,
    dismissed: bool = false,

    pub fn begin(src: Src, max_w: ?f32, max_h: ?f32) Overlay {
        const fw = dvui.widgetAlloc(dvui.FloatingWidget);
        fw.init(src, .{}, .{ .rect = .cast(dvui.windowRect()), .background = true, .color_fill = T.alpha(dvui.Color.black, 0.25), .padding = .{} });
        const win = dvui.windowRect();
        const top: f32 = 44;
        const side: f32 = 32;
        const avail_w = win.w - side * 2;
        const avail_h = win.h - top - 32;
        const w = if (max_w) |m| @min(m, avail_w) else avail_w;
        const h = if (max_h) |m| @min(m, avail_h) else avail_h;
        var holder = dvui.box(@src(), .{}, .{ .expand = .both, .padding = .{ .x = side, .y = top, .w = side, .h = 32 }, .margin = .{} });
        _ = &holder;
        const card = dvui.box(@src(), .{ .dir = .vertical }, .{
            .gravity_x = 0.5,
            .gravity_y = 0.5,
            .max_size_content = .size(.{ .w = w, .h = h }),
            .min_size_content = .{ .w = w, .h = 10 },
            .background = true,
            .color_fill = T.content,
            .corner_radius = Rect.all(T.panel_radius),
            .padding = .{},
            .margin = .{},
        });
        holder_stack[holder_depth] = holder;
        holder_depth += 1;
        return .{ .fw = fw, .card = card };
    }

    /// Cierra la tarjeta; devuelve true si se hizo clic fuera de ella.
    pub fn end(o: *Overlay) bool {
        const card_rect = o.card.data().borderRectScale().r;
        o.card.deinit();
        holder_depth -= 1;
        holder_stack[holder_depth].deinit();
        var outside = false;
        for (dvui.events()) |*e| {
            if (e.handled or e.evt != .mouse) continue;
            const m = e.evt.mouse;
            if (m.action != .press or m.floating_win != o.fw.data().id) continue;
            if (!card_rect.contains(m.p)) {
                outside = true;
                e.handled = true;
            }
        }
        o.fw.deinit();
        return outside;
    }
};

var holder_stack: [4]*dvui.BoxWidget = undefined;
var holder_depth: usize = 0;

/// Cabecera de modal: título + botón cerrar. Devuelve true al cerrar.
pub fn header(src: Src, title: []const u8) bool {
    var row = kit.hstack(src, .{ .expand = .horizontal, .padding = .{ .x = 22, .w = 22 }, .min_size_content = .{ .w = 10, .h = 62 } });
    defer row.deinit();
    kit.text(@src(), title, 17, .bold, T.text_primary, .{ .gravity_y = 0.5 });
    kit.spacer(@src());
    return closeButton(@src());
}

pub fn closeButton(src: Src) bool {
    var b = kit.pressable(src, .{
        .min_size_content = .{ .w = 32, .h = 32 },
        .max_size_content = .size(.{ .w = 32, .h = 32 }),
        .background = true,
        .color_fill = T.surface,
        .color_fill_hover = T.selected,
        .color_fill_press = T.selected,
        .corner_radius = Rect.all(16),
        .gravity_y = 0.5,
    });
    defer b.deinit();
    kit.icon(@src(), "x", 14, if (b.hovered()) T.text_primary else T.text_muted, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    kit.tooltip(@src(), b.data(), "Cerrar (Esc)");
    return b.clicked();
}

/// Barra inferior gris de un modal (botones a la derecha).
pub fn footer(src: Src) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = T.surface,
        // Esquinas inferiores redondeadas como la tarjeta (dvui no recorta el fondo de los hijos).
        .corner_radius = .{ .w = T.panel_radius, .h = T.panel_radius },
        .padding = .{ .x = 22, .y = 16, .w = 22, .h = 16 },
        .margin = .{},
    });
}

pub const ConfirmResult = enum { none, cancel, confirm };

/// Diálogo de confirmación destructiva (como `.confirmationDialog`).
pub fn confirm(src: Src, title: []const u8, message: []const u8, action: []const u8) ConfirmResult {
    var o = Overlay.begin(src, 420, null);
    var result: ConfirmResult = .none;
    {
        var v = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 22, .y = 22, .w = 22, .h = 18 } });
        defer v.deinit();
        kit.paragraph(@src(), title, 17, .bold, T.text_primary, .{});
        kit.gap(@src(), 1, 10);
        kit.paragraph(@src(), message, 14, .regular, T.text_muted, .{});
    }
    {
        var f = footer(@src());
        defer f.deinit();
        kit.spacer(@src());
        if (kit.button(@src(), .text, "Cancelar", .{}, .{})) result = .cancel;
        if (kit.button(@src(), .primary, action, .{ .tint = T.danger }, .{})) result = .confirm;
    }
    if (o.end()) result = .cancel;
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        if (e.evt.key.action == .down and e.evt.key.code == .escape) {
            result = .cancel;
            e.handled = true;
        }
    }
    return result;
}

// MARK: - Nuevo proyecto

var np_name: std.ArrayList(u8) = .empty;
var np_summary: std.ArrayList(u8) = .empty;
var np_focused = false;

fn closeNewProject() void {
    app.state.modal = .none;
    np_name.clearRetainingCapacity();
    np_summary.clearRetainingCapacity();
    np_focused = false;
}

fn newProject() void {
    const s = &app.state;
    var o = Overlay.begin(@src(), 480, null);
    if (header(@src(), "Nuevo proyecto")) closeNewProject();
    var submit = false;
    {
        var v = kit.vstack(@src(), .{ .expand = .horizontal, .padding = Rect.all(22) });
        defer v.deinit();
        kit.paragraph(@src(), "Dale un nombre a tu proyecto. Podrás cambiarlo más tarde.", 15, .regular, T.text_muted, .{});
        kit.gap(@src(), 1, 20);
        {
            var fv = kit.vstack(@src(), .{ .expand = .horizontal });
            defer fv.deinit();
            kit.text(@src(), "Nombre", 13, .semibold, T.text_primary, .{});
            kit.gap(@src(), 1, 8);
            var te = kit.textField(@src(), &np_name, "Mi proyecto", 15, .{});
            if (!np_focused) {
                // El modal (ventana flotante) también tiene que tener el foco.
                dvui.focusSubwindow(dvui.subwindowCurrentId(), null);
                dvui.focusWidget(te.data().id, null, null);
                np_focused = true;
            }
            if (te.enter_pressed) submit = true;
            te.deinit();
        }
        kit.gap(@src(), 1, 20);
        kit.labeledField(@src(), "Descripción (opcional)", &np_summary, "", true);
    }
    const name = std.mem.trim(u8, np_name.items, " \t\n");
    {
        var f = footer(@src());
        defer f.deinit();
        kit.spacer(@src());
        if (kit.button(@src(), .text, "Cancelar", .{}, .{})) closeNewProject();
        if (kit.button(@src(), .primary, "Crear proyecto", .{ .enabled = name.len > 0 }, .{})) submit = true;
    }
    if (o.end()) closeNewProject();
    if (submit and name.len > 0 and s.modal == .new_project) {
        s.createProject(name, std.mem.trim(u8, np_summary.items, " \t\n")) catch {};
        closeNewProject();
    }
}
