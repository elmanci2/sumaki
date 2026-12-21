//! Menús desplegables con el aspecto de los de macOS (fondo blanco, opciones de 13 pt, marca ✓).
const std = @import("std");
const dvui = @import("dvui");
const T = @import("theme.zig");
const kit = @import("kit.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;

pub const menu_opts: dvui.Options = .{
    .background = true,
    .color_fill = T.content,
    .color_border = T.field_border,
    .border = Rect.all(1),
    .corner_radius = Rect.all(8),
    .padding = Rect.all(5),
    .box_shadow = .{ .color = .black, .alpha = 0.12, .fade = 12, .offset = .{ .x = 0, .y = 4 } },
};

/// Abre un menú bajo `from` (rect natural de la ventana).
pub fn open(src: Src, from: Rect.Natural) *dvui.FloatingMenuWidget {
    return dvui.floatingMenu(src, .{ .from = from, .avoid = .vertical }, menu_opts);
}

/// Título de sección (gris, pequeño).
pub fn header(src: Src, title: []const u8) void {
    kit.text(src, title, 11, .semibold, T.text_muted, .{ .margin = .{ .x = 10, .y = 4, .w = 10, .h = 2 } });
}

pub fn separator(src: Src) void {
    kit.divider(src, .{ .margin = .{ .x = 8, .y = 4, .w = 8, .h = 4 }, .color_fill = T.divider });
}

pub const ItemOpts = struct {
    icon: ?[]const u8 = null,
    /// Con hueco de marca a la izquierda (true/false = marcado o no).
    checked: ?bool = null,
    enabled: bool = true,
    color: dvui.Color = T.text_primary,
    submenu: bool = false,
    id: usize = 0,
};

/// Opción del menú. Devuelve su rect si se ha elegido (o, en un submenú, si está abierto).
pub fn item(src: Src, label: []const u8, o: ItemOpts) ?Rect.Natural {
    const prev = dvui.alpha(if (o.enabled) 1 else 0.4);
    defer dvui.alphaSet(prev);
    var mi = dvui.menuItem(src, .{ .submenu = o.submenu }, .{
        .id_extra = o.id,
        .expand = .horizontal,
        .padding = .{ .x = 8, .y = 4, .w = 10, .h = 4 },
        .margin = .{},
        .corner_radius = Rect.all(5),
        .color_fill_hover = T.active_fill,
        .color_fill_press = T.active_fill,
        .min_size_content = .{ .w = 150, .h = 18 },
    });
    defer mi.deinit();
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    if (o.checked) |c| {
        if (c) kit.icon(@src(), "check", 12, o.color, .{ .gravity_y = 0.5 }) else kit.gap(@src(), 12, 1);
        kit.gap(@src(), 6, 1);
    }
    if (o.icon) |ic| {
        kit.icon(@src(), ic, 13, o.color, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 7, 1);
    }
    kit.text(@src(), label, 13, .regular, o.color, .{ .gravity_y = 0.5 });
    if (o.submenu) {
        kit.spacer(@src());
        kit.gap(@src(), 14, 1);
        kit.icon(@src(), "chevron-right", 11, T.text_muted, .{ .gravity_y = 0.5 });
    }
    const r = mi.activeRect();
    if (!o.enabled) return null;
    return r;
}

/// Botón que abre un menú. Uso:
/// `var t = menu.trigger(@src(), opts); …contenido…; if (t.finish()) |r| { var fm = menu.open(@src(), r); … }; t.deinit();`
pub const Trigger = struct {
    m: *dvui.MenuWidget,
    mi: *dvui.MenuItemWidget,

    pub fn finish(t: *Trigger) ?Rect.Natural {
        const r = t.mi.activeRect();
        t.mi.deinit();
        return r;
    }

    pub fn deinit(t: *Trigger) void {
        t.m.deinit();
    }

    pub fn data(t: *Trigger) *dvui.WidgetData {
        return t.mi.data();
    }
};

pub fn trigger(src: Src, opts: dvui.Options) Trigger {
    const m = dvui.menu(src, .horizontal, .{ .background = false, .padding = .{}, .margin = .{}, .gravity_y = opts.gravity_y });
    const mi = dvui.menuItem(@src(), .{ .submenu = true }, (dvui.Options{ .margin = .{}, .padding = .{} }).override(opts));
    if (mi.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt)) dvui.cursorSet(.hand);
    return .{ .m = m, .mi = mi };
}
