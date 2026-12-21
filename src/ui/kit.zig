//! Componentes de la interfaz (réplica de Buttons.swift, DesignSystem.swift y Fields.swift).
const std = @import("std");
const dvui = @import("dvui");
const assets = @import("assets");
const T = @import("theme.zig");

const Color = dvui.Color;
const Options = dvui.Options;
const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;

/// Memoria por fotograma.
pub fn frameAlloc() std.mem.Allocator {
    return dvui.currentWindow().arena();
}

pub fn fmt(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(frameAlloc(), f, args) catch "";
}

// MARK: - Contenedores

pub fn vstack(src: Src, opts: Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, (Options{ .padding = .{}, .margin = .{} }).override(opts));
}

pub fn hstack(src: Src, opts: Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, (Options{ .padding = .{}, .margin = .{} }).override(opts));
}

/// Espacio fijo (w × h).
/// Contador para dar id único a las piezas sin estado (huecos, separadores) aunque estén en bucles.
var anon: usize = 0;
/// Al empezar cada fotograma (los ids deben repetirse igual de un fotograma a otro).
pub fn beginFrame() void {
    anon = 0;
}

fn nextAnon() usize {
    anon +%= 1;
    return anon;
}

pub fn gap(src: Src, w: f32, h: f32) void {
    var b = dvui.box(src, .{}, .{ .id_extra = nextAnon(), .min_size_content = .{ .w = w, .h = h }, .padding = .{}, .margin = .{} });
    b.deinit();
}

/// Ocupa el espacio que sobra en una fila (como `Spacer()`).
pub fn spacer(src: Src) void {
    var b = dvui.box(src, .{}, .{ .id_extra = nextAnon(), .expand = .horizontal, .padding = .{}, .margin = .{} });
    b.deinit();
}

pub fn vspacer(src: Src) void {
    var b = dvui.box(src, .{}, .{ .id_extra = nextAnon(), .expand = .vertical, .padding = .{}, .margin = .{} });
    b.deinit();
}

/// Columna centrada de ancho máximo `max_w` (como `.frame(maxWidth:).frame(maxWidth: .infinity)`).
/// `max_w` incluye el relleno. Devuelve la caja interior (hay que cerrar las dos: `col.deinit()`).
pub const Column = struct {
    outer: *dvui.BoxWidget,
    inner: *dvui.BoxWidget,
    pub fn deinit(c: Column) void {
        c.inner.deinit();
        c.outer.deinit();
    }
};

pub fn column(src: Src, max_w: f32, padding: Rect, opts: Options) Column {
    const outer = dvui.box(src, .{ .dir = .vertical }, (Options{ .expand = .horizontal, .padding = .{}, .margin = .{} }).override(opts));
    const avail = outer.data().contentRect().w;
    const w = @max(0, @min(avail, max_w) - padding.x - padding.w);
    const inner = dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_x = 0.5, .padding = padding, .margin = .{}, .min_size_content = .{ .w = w, .h = 0 }, .max_size_content = .width(w) });
    return .{ .outer = outer, .inner = inner };
}

/// Tarjeta gris suave (`.card()`).
pub fn card(src: Src, opts: Options) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, (Options{
        .background = true,
        .color_fill = T.surface,
        .corner_radius = Rect.all(T.card_radius),
        .padding = Rect.all(16),
        .margin = .{},
        .expand = .horizontal,
    }).override(opts));
}

/// Línea divisoria de 1 px.
pub fn divider(src: Src, opts: Options) void {
    var b = dvui.box(src, .{}, (Options{ .id_extra = nextAnon(), .background = true, .color_fill = T.divider, .min_size_content = .{ .w = 1, .h = 1 }, .expand = .horizontal, .padding = .{}, .margin = .{} }).override(opts));
    b.deinit();
}

pub fn vdivider(src: Src, opts: Options) void {
    var b = dvui.box(src, .{}, (Options{ .id_extra = nextAnon(), .background = true, .color_fill = T.divider, .min_size_content = .{ .w = 1, .h = 1 }, .expand = .vertical, .padding = .{}, .margin = .{} }).override(opts));
    b.deinit();
}

// MARK: - Texto

/// Una línea de texto (se corta con "…").
pub fn text(src: Src, str: []const u8, size: f32, weight: T.Weight, color: Color, opts: Options) void {
    dvui.labelNoFmt(src, str, .{}, (Options{ .font = T.font(size, weight), .color_text = color, .padding = .{}, .margin = .{} }).override(opts));
}

/// Texto con varias líneas (ajusta al ancho disponible).
pub fn paragraph(src: Src, str: []const u8, size: f32, weight: T.Weight, color: Color, opts: Options) void {
    var tl = dvui.textLayout(src, .{ .break_lines = true }, (Options{ .background = false, .padding = .{}, .margin = .{}, .expand = .horizontal }).override(opts));
    tl.addText(str, .{ .font = T.font(size, weight), .color_text = color });
    tl.deinit();
}

/// Mayúsculas (latinas con tilde incluidas).
pub fn upper(str: []const u8) []const u8 {
    const out = frameAlloc().dupe(u8, str) catch return str;
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        if (out[i] < 0x80) {
            out[i] = std.ascii.toUpper(out[i]);
        } else if (out[i] == 0xC3 and i + 1 < out.len and out[i + 1] >= 0xA0 and out[i + 1] <= 0xBE and out[i + 1] != 0xB7) {
            out[i + 1] -= 0x20;
            i += 1;
        }
    }
    return out;
}

/// Título de sección pequeño en gris y mayúsculas.
pub fn sectionLabel(src: Src, title: []const u8, opts: Options) void {
    text(src, upper(title), 12, .semibold, T.text_muted, opts);
}

// MARK: - Iconos

var icon_cache: std.StringHashMapUnmanaged([]const u8) = .empty;
var icon_gpa: std.mem.Allocator = undefined;

pub fn initIcons(gpa: std.mem.Allocator) void {
    icon_gpa = gpa;
}

/// Copia del SVG con `ry` igual a `rx` en cada `rx="…"` que no lo tenga.
fn withRy(svg: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(icon_gpa);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, svg, i, " rx=\"")) |at| {
        const start = at + 5;
        const end = std.mem.indexOfScalarPos(u8, svg, start, '"') orelse break;
        try out.appendSlice(icon_gpa, svg[i .. end + 1]);
        const tag_end = std.mem.indexOfScalarPos(u8, svg, end, '>') orelse svg.len;
        if (std.mem.indexOf(u8, svg[end..tag_end], " ry=") == null) {
            try out.print(icon_gpa, " ry=\"{s}\"", .{svg[start..end]});
        }
        i = end + 1;
    }
    try out.appendSlice(icon_gpa, svg[i..]);
    return out.toOwnedSlice(icon_gpa);
}

/// TVG del icono (se convierte del SVG de Lucide la primera vez). "play-fill" = relleno.
pub fn tvgFor(name: []const u8) []const u8 {
    if (icon_cache.get(name)) |t| return t;
    const filled = std.mem.endsWith(u8, name, "-fill");
    const base = if (filled) name[0 .. name.len - 5] else name;
    for (assets.icons) |ic| {
        if (!std.mem.eql(u8, ic.name, base)) continue;
        var svg = std.mem.replaceOwned(u8, icon_gpa, ic.svg, "currentColor", "black") catch return "";
        if (filled) {
            const f = std.mem.replaceOwned(u8, icon_gpa, svg, "fill=\"none\"", "fill=\"black\"") catch return "";
            icon_gpa.free(svg);
            // tinyvg necesita ry junto a rx en los rectángulos rellenos.
            svg = withRy(f) catch return "";
            icon_gpa.free(f);
        }
        defer icon_gpa.free(svg);
        const tvg = dvui.svgToTvg(icon_gpa, svg) catch {
            std.log.warn("icono {s}: no se pudo convertir", .{name});
            return "";
        };
        const key = icon_gpa.dupe(u8, name) catch return tvg;
        icon_cache.put(icon_gpa, key, tvg) catch {};
        return tvg;
    }
    std.log.warn("icono desconocido: {s}", .{name});
    return "";
}

/// Símbolos SF ".fill" con el signo recortado (checkmark.circle.fill, xmark.octagon.fill...):
/// forma rellena del color y el signo encima en blanco.
const Composite = struct { name: []const u8, shape: []const u8, mark: []const u8 };
const composites = [_]Composite{
    .{ .name = "circle-check-fill", .shape = "circle-shape-fill", .mark = "check-mark" },
    .{ .name = "circle-x-fill", .shape = "circle-shape-fill", .mark = "x-mark" },
    .{ .name = "octagon-x-fill", .shape = "octagon-shape-fill", .mark = "x-mark" },
    .{ .name = "triangle-alert-fill", .shape = "triangle-shape-fill", .mark = "alert-mark" },
};

pub fn icon(src: Src, name: []const u8, size: f32, color: Color, opts: Options) void {
    iconCutout(src, name, size, color, T.white, opts);
}

/// Como `icon`, pero el signo de los símbolos compuestos (el "!" del triángulo, la X...) va en
/// `mark_color`: en SF ese signo es un hueco, así que sobre un recuadro de color se ve ese color.
pub fn iconCutout(src: Src, name: []const u8, size: f32, color: Color, mark_color: Color, opts: Options) void {
    for (composites) |c| {
        if (!std.mem.eql(u8, c.name, name)) continue;
        var ov = dvui.overlay(src, (Options{ .min_size_content = .{ .w = size, .h = size }, .padding = .{}, .margin = .{} }).override(opts));
        icon(@src(), c.shape, size, color, .{});
        const rs = ov.data().contentRectScale();
        ov.deinit();
        drawIcon(c.mark, rs.r, rs.s, mark_color);
        return;
    }
    const tvg = tvgFor(name);
    if (tvg.len == 0) {
        gap(src, size, size);
        return;
    }
    const filled = std.mem.endsWith(u8, name, "-fill");
    // El nombre lleva el color: dvui guarda la textura del icono por nombre.
    const key = fmt("{s}#{x}{x}{x}{x}", .{ name, color.r, color.g, color.b, color.a });
    dvui.icon(src, key, tvg, .{
        .fill_color = if (filled) color else T.clear,
        .stroke_color = color,
    }, (Options{ .min_size_content = .{ .w = size, .h = size }, .padding = .{}, .margin = .{}, .color_text = color }).override(opts));
}

/// Cuadradito de color con un icono blanco.
pub fn iconTile(src: Src, name: []const u8, color: Color, size: f32, opts: Options) void {
    var b = dvui.box(src, .{}, (Options{
        .background = true,
        .color_fill = color,
        .corner_radius = Rect.all(size * 0.3),
        .min_size_content = .{ .w = size, .h = size },
        .max_size_content = .size(.{ .w = size, .h = size }),
        .padding = .{},
        .margin = .{},
    }).override(opts));
    defer b.deinit();
    // SF "questionmark": un "?" en negrita (Lucide no tiene el signo suelto).
    if (std.mem.eql(u8, name, "questionmark")) {
        text(@src(), "?", size * 0.55, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        return;
    }
    // SF "doc.text.fill": hoja blanca con las líneas recortadas (del color del recuadro).
    if (std.mem.eql(u8, name, "file-text-fill")) {
        var ov = dvui.overlay(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        icon(@src(), name, size * 0.5, T.white, .{});
        const rs = ov.data().contentRectScale();
        ov.deinit();
        drawIcon("file-text-lines", rs.r, rs.s, color);
        return;
    }
    iconCutout(@src(), name, size * 0.5, T.white, color, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
}

/// Lo mismo con texto (iniciales).
pub fn textTile(src: Src, str: []const u8, color: Color, size: f32, opts: Options) void {
    var b = dvui.box(src, .{}, (Options{
        .background = true,
        .color_fill = color,
        .corner_radius = Rect.all(size * 0.3),
        .min_size_content = .{ .w = size, .h = size },
        .max_size_content = .size(.{ .w = size, .h = size }),
        .padding = .{},
        .margin = .{},
    }).override(opts));
    defer b.deinit();
    text(@src(), str, size * 0.4, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
}

// MARK: - Botones

/// Zona pulsable con fondo propio. Uso: `var b = pressable(...); defer b.deinit(); ... b.clicked()`.
pub fn pressable(src: Src, opts: Options) *dvui.ButtonWidget {
    const bw = dvui.widgetAlloc(dvui.ButtonWidget);
    bw.init(src, .{ .draw_focus = false }, (Options{ .margin = .{}, .padding = .{}, .corner_radius = .{}, .background = false }).override(opts));
    bw.processEvents();
    bw.drawBackground();
    if (bw.hovered()) dvui.cursorSet(.hand);
    return bw;
}

pub const ButtonKind = enum { primary, secondary, compact, text };

pub const ButtonOpts = struct {
    icon: ?[]const u8 = null,
    tint: Color = T.ink,
    enabled: bool = true,
    /// Ocupa todo el ancho.
    full: bool = false,
    /// Texto a la derecha (atajo).
    trailing: ?[]const u8 = null,
    text_color: ?Color = null,
};

/// Botón con los estilos de la app. Devuelve true al pulsarlo (si está activo).
pub fn button(src: Src, kind: ButtonKind, label: []const u8, bo: ButtonOpts, opts: Options) bool {
    const base: Options = switch (kind) {
        .primary => .{
            .background = true,
            .color_fill = bo.tint,
            .color_fill_hover = bo.tint,
            .color_fill_press = T.alpha(bo.tint, 0.82),
            .corner_radius = Rect.all(9),
            .padding = .{ .x = 20, .w = 20 },
            .min_size_content = .{ .w = 0, .h = 40 },
        },
        .secondary => .{
            .background = true,
            .color_fill = T.content,
            .color_fill_hover = T.content,
            .color_fill_press = T.selected,
            .color_border = T.divider,
            .border = Rect.all(1),
            .corner_radius = Rect.all(9),
            .padding = .{ .x = 18, .w = 18 },
            .min_size_content = .{ .w = 0, .h = 38 },
        },
        .compact => .{
            .background = true,
            .color_fill = T.button,
            .color_fill_hover = T.hover,
            .color_fill_press = T.selected,
            .corner_radius = Rect.all(9),
            .padding = .{ .x = if (label.len == 0) 8 else 12, .w = if (label.len == 0) 8 else 12 },
            .min_size_content = .{ .w = 14, .h = 30 },
        },
        .text => .{
            .background = false,
            .padding = .{ .x = 14, .w = 14 },
            .min_size_content = .{ .w = 0, .h = 36 },
        },
    };
    const prev_alpha = if (!bo.enabled) dvui.alpha(if (kind == .primary) 0.35 else 0.4) else dvui.alpha(1);
    defer dvui.alphaSet(prev_alpha);

    var o = base.override(opts);
    if (bo.full) o.expand = .horizontal;
    var b = pressable(src, o);
    defer b.deinit();
    const fg: Color = bo.text_color orelse switch (kind) {
        .primary => T.white,
        .secondary, .compact => T.text_primary,
        .text => if (b.pressed()) T.alpha(T.text_muted, 0.6) else T.text_muted,
    };
    const size: f32 = if (kind == .compact) 13 else 14;
    const weight: T.Weight = switch (kind) {
        .primary => .semibold,
        else => .medium,
    };
    var row = hstack(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    defer row.deinit();
    if (bo.icon) |ic| {
        icon(@src(), ic, size, fg, .{});
        if (label.len > 0) gap(@src(), 7, 1);
    }
    if (label.len > 0) text(@src(), label, size, weight, fg, .{ .gravity_y = 0.5 });
    if (bo.trailing) |t| {
        gap(@src(), 8, 1);
        text(@src(), t, 11, .regular, T.alpha(fg, 0.6), .{ .gravity_y = 0.5 });
    }
    return b.clicked() and bo.enabled;
}

pub fn primary(src: Src, label: []const u8, bo: ButtonOpts) bool {
    return button(src, .primary, label, bo, .{});
}

pub fn secondary(src: Src, label: []const u8, bo: ButtonOpts) bool {
    return button(src, .secondary, label, bo, .{});
}

pub fn compact(src: Src, label: []const u8, bo: ButtonOpts) bool {
    return button(src, .compact, label, bo, .{});
}

/// Botón de solo icono, sin fondo (gris).
pub fn iconButton(src: Src, name: []const u8, size: f32, color: Color, opts: Options) bool {
    var b = pressable(src, (Options{ .padding = Rect.all(4), .corner_radius = Rect.all(6), .background = true, .color_fill = T.clear, .color_fill_hover = T.hover, .color_fill_press = T.selected }).override(opts));
    defer b.deinit();
    icon(@src(), name, size, color, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    return b.clicked();
}

/// Atajo de teclado ("⌘," en macOS, "Ctrl+," en otros sistemas).
pub fn shortcutLabel(src: Src, key: []const u8, color: Color, opts: Options) void {
    var row = hstack(src, (Options{ .gravity_y = 0.5 }).override(opts));
    defer row.deinit();
    if (@import("builtin").os.tag == .macos) {
        icon(@src(), "command", 10, color, .{ .gravity_y = 0.5 });
        text(@src(), key, 11, .regular, color, .{ .gravity_y = 0.5 });
    } else {
        text(@src(), fmt("Ctrl+{s}", .{key}), 11, .regular, color, .{ .gravity_y = 0.5 });
    }
}

// MARK: - Piezas

/// Valor destacado con su etiqueta gris encima.
pub fn statValue(src: Src, title: []const u8, value: []const u8, size: f32, opts: Options) void {
    var v = vstack(src, opts);
    defer v.deinit();
    text(@src(), title, 12, .medium, T.text_muted, .{});
    gap(@src(), 1, 4);
    text(@src(), value, size, .semibold, T.text_primary, .{});
}

/// Chip blanco con icono de color; apagado: icono de ojo tachado y texto gris.
pub fn pillChip(src: Src, title: []const u8, icon_name: ?[]const u8, color: Color, is_on: bool, opts: Options) bool {
    var b = pressable(src, (Options{
        .background = true,
        .color_fill = T.content,
        .color_fill_hover = T.hover,
        .color_fill_press = T.selected,
        .border = Rect.all(1),
        .color_border = T.divider,
        .corner_radius = Rect.all(8),
        .padding = .{ .x = if (icon_name == null) 14 else 5, .w = if (title.len == 0) 5 else 14 },
        .min_size_content = .{ .w = 0, .h = 30 },
    }).override(opts));
    defer b.deinit();
    var row = hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    if (icon_name) |ic| {
        iconTile(@src(), if (is_on) ic else "eye-off", if (is_on) color else T.text_muted, 20, .{});
        if (title.len > 0) gap(@src(), 7, 1);
    }
    if (title.len > 0) text(@src(), title, 13, .medium, if (is_on) T.text_primary else T.text_muted, .{ .gravity_y = 0.5 });
    return b.clicked();
}

/// Selector segmentado: la opción elegida en pastel. Devuelve el índice pulsado (o null).
pub fn segmented(src: Src, options: []const []const u8, selected_index: usize, opts: Options) ?usize {
    var out: ?usize = null;
    var bar = dvui.box(src, .{ .dir = .horizontal }, (Options{
        .background = true,
        .color_fill = T.button,
        .corner_radius = Rect.all(8),
        .padding = Rect.all(3),
        .margin = .{},
    }).override(opts));
    defer bar.deinit();
    for (options, 0..) |o, i| {
        const sel = i == selected_index;
        var b = pressable(@src(), .{
            .id_extra = i,
            .background = true,
            .color_fill = if (sel) T.active_fill else T.clear,
            .color_fill_hover = if (sel) T.active_fill else T.hover,
            .color_fill_press = if (sel) T.active_fill else T.selected,
            .corner_radius = Rect.all(6),
            .padding = .{ .x = 12, .w = 12 },
            .min_size_content = .{ .w = 0, .h = 26 },
            .margin = .{ .x = if (i == 0) 0 else 2 },
        });
        text(@src(), o, 12, .semibold, if (sel) T.active_text else T.text_secondary, .{ .gravity_y = 0.5, .gravity_x = 0.5 });
        if (b.clicked()) out = i;
        b.deinit();
    }
    return out;
}

/// Barra de progreso fina.
pub fn progressBar(src: Src, value: f64, total: f64, color: Color, height: f32, opts: Options) void {
    var b = dvui.box(src, .{}, (Options{ .expand = .horizontal, .min_size_content = .{ .w = 20, .h = height }, .padding = .{}, .margin = .{} }).override(opts));
    defer b.deinit();
    const rs = b.data().contentRectScale();
    const r = rs.r;
    const radius = Rect.Physical.all(@min(8 * rs.s, r.h / 2));
    r.fill(radius, .{ .color = T.surface_strong, .fade = 1 });
    const frac: f32 = @floatCast(std.math.clamp(value / @max(total, 0.0001), 0, 1));
    if (frac > 0) {
        var fr = r;
        fr.w = @max(r.h, r.w * frac);
        fr.fill(radius, .{ .color = color, .fade = 1 });
    }
}

/// Estado vacío centrado.
pub fn emptyState(src: Src, icon_name: []const u8, color: Color, title: []const u8, message: []const u8, action: ?[]const u8, opts: Options) bool {
    var outer = vstack(src, (Options{ .expand = .both, .padding = Rect.all(40) }).override(opts));
    defer outer.deinit();
    var v = vstack(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5, .max_size_content = .width(420) });
    defer v.deinit();
    iconTile(@src(), icon_name, color, 56, .{ .gravity_x = 0.5 });
    gap(@src(), 1, 14);
    text(@src(), title, 20, .semibold, T.text_primary, .{ .gravity_x = 0.5 });
    gap(@src(), 1, 14);
    centeredParagraph(@src(), message, 14, .regular, T.text_muted, .{});
    var clicked = false;
    if (action) |a| {
        gap(@src(), 1, 20);
        clicked = button(@src(), .primary, a, .{}, .{ .gravity_x = 0.5 });
    }
    return clicked;
}

/// Párrafo centrado: una etiqueta por línea (dvui no centra textLayout).
pub fn centeredParagraph(src: Src, str: []const u8, size: f32, weight: T.Weight, color: Color, opts: Options) void {
    var v = vstack(src, (Options{ .expand = .horizontal }).override(opts));
    defer v.deinit();
    const f = T.font(size, weight);
    const max_w = v.data().contentRect().w;
    const width = if (max_w > 50) max_w else 420;
    var lines: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, str, ' ');
    var line_start: ?usize = null;
    var line_end: usize = 0;
    while (words.next()) |w| {
        const start = @intFromPtr(w.ptr) - @intFromPtr(str.ptr);
        const end = start + w.len;
        if (line_start) |ls| {
            if (f.textSize(str[ls..end]).w > width) {
                lines.append(frameAlloc(), str[ls..line_end]) catch {};
                line_start = start;
            }
        } else line_start = start;
        line_end = end;
    }
    if (line_start) |ls| lines.append(frameAlloc(), str[ls..line_end]) catch {};
    for (lines.items, 0..) |l, i| {
        text(@src(), l, size, weight, color, .{ .gravity_x = 0.5, .id_extra = i });
    }
}

// MARK: - Campos

/// Campo de texto de una línea con el estilo de la app. Devuelve el widget (para leer/cambiar el texto).
pub fn textField(src: Src, buffer: *std.ArrayList(u8), placeholder: []const u8, size: f32, opts: Options) *dvui.TextEntryWidget {
    const te = dvui.widgetAlloc(dvui.TextEntryWidget);
    te.init(src, .{
        .text = .{ .array_list = .{ .backing = buffer, .allocator = fieldAllocator() } },
        .placeholder = placeholder,
    }, (Options{
        .background = true,
        .color_fill = T.field,
        .color_border = T.field_border,
        .border = .{},
        .corner_radius = Rect.all(10),
        .padding = .{ .x = 14, .y = 11, .w = 14, .h = 11 },
        .margin = .{},
        .font = T.font(size, .regular),
        .color_text = T.text_primary,
        .expand = .horizontal,
    }).override(opts));
    te.processEvents();
    te.draw();
    return te;
}

/// Campo de varias líneas.
pub fn textArea(src: Src, buffer: *std.ArrayList(u8), placeholder: []const u8, size: f32, min_height: f32, opts: Options) *dvui.TextEntryWidget {
    const te = dvui.widgetAlloc(dvui.TextEntryWidget);
    te.init(src, .{
        .text = .{ .array_list = .{ .backing = buffer, .allocator = fieldAllocator(), .limit = 1_000_000 } },
        .placeholder = placeholder,
        .multiline = true,
        .break_lines = true,
        .scroll_horizontal = false,
    }, (Options{
        .background = true,
        .color_fill = T.field,
        .border = .{},
        .corner_radius = Rect.all(10),
        .padding = .{ .x = 14, .y = 11, .w = 14, .h = 11 },
        .margin = .{},
        .font = T.font(size, .regular),
        .color_text = T.text_primary,
        .expand = .horizontal,
        .min_size_content = .{ .w = 100, .h = min_height },
    }).override(opts));
    te.processEvents();
    te.draw();
    return te;
}

var field_gpa: std.mem.Allocator = std.heap.page_allocator;

pub fn setFieldAllocator(a: std.mem.Allocator) void {
    field_gpa = a;
}

pub fn fieldAllocator() std.mem.Allocator {
    return field_gpa;
}

/// Campo con etiqueta encima (`LabeledField`).
pub fn labeledField(src: Src, label: []const u8, buffer: *std.ArrayList(u8), placeholder: []const u8, multiline: bool) void {
    var v = vstack(src, .{ .expand = .horizontal });
    defer v.deinit();
    text(@src(), label, 13, .semibold, T.text_primary, .{});
    gap(@src(), 1, 8);
    if (multiline) {
        var te = textArea(@src(), buffer, placeholder, 15, 53, .{});
        te.deinit();
    } else {
        var te = textField(@src(), buffer, placeholder, 15, .{});
        te.deinit();
    }
}

// MARK: - Dibujo

/// Rellena un rectángulo (coordenadas del widget `wd`) con esquinas redondeadas.
pub fn fillRect(wd: *dvui.WidgetData, r: Rect, radius: f32, color: Color) void {
    const rs = wd.contentRectScale();
    const pr = rs.rectToPhysical(r);
    pr.fill(Rect.Physical.all(radius * rs.s), .{ .color = color, .fade = 1 });
}

/// Muestra un aviso emergente al pasar el ratón sobre `wd`.
pub fn tooltip(src: Src, wd: *dvui.WidgetData, str: []const u8) void {
    dvui.tooltip(src, .{ .active_rect = wd.borderRectScale().r }, "{s}", .{str}, .{
        .font = T.font(12, .regular),
        .color_text = T.text_primary,
        .color_fill = T.content,
        .color_border = T.divider,
        .corner_radius = Rect.all(6),
    });
}

// MARK: - Controles de macOS

/// Interruptor pequeño (`Toggle(...).toggleStyle(.switch).controlSize(.small)`) con su texto a la izquierda.
/// Devuelve true si ha cambiado.
pub fn toggleSwitch(src: Src, label: []const u8, value: *bool, tint: Color, opts: Options) bool {
    return switchControl(src, label, value, tint, .{ .w = 32, .h = 18, .knob_w = 14 }, opts);
}

/// Interruptor de tamaño normal (`Toggle(...).toggleStyle(.switch)`): 55×24 con el botón en píldora (macOS 26).
pub fn toggleSwitchRegular(src: Src, label: []const u8, value: *bool, tint: Color, opts: Options) bool {
    return switchControl(src, label, value, tint, .{ .w = 55, .h = 24, .knob_w = 32 }, opts);
}

const SwitchSize = struct { w: f32, h: f32, knob_w: f32 };

fn switchControl(src: Src, label: []const u8, value: *bool, tint: Color, size: SwitchSize, opts: Options) bool {
    var b = pressable(src, (Options{ .gravity_y = 0.5 }).override(opts));
    defer b.deinit();
    var row = hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    if (label.len > 0) {
        text(@src(), label, 13, .regular, T.text_primary, .{ .gravity_y = 0.5 });
        gap(@src(), 8, 1);
    }
    var track = hstack(@src(), .{ .min_size_content = .{ .w = size.w, .h = size.h }, .max_size_content = .size(.{ .w = size.w, .h = size.h }), .gravity_y = 0.5 });
    const rs = track.data().contentRectScale();
    track.deinit();
    const r = rs.r;
    // Apagado: gris un poco más oscuro que la pista del slider (#E1E1E1 sobre la tarjeta, medido en macOS).
    r.fill(.all(r.h / 2), .{ .color = if (value.*) tint else T.alpha(T.text_primary, 0.12), .fade = 1 });
    const inset = 2 * rs.s;
    const kh = r.h - 2 * inset;
    const kw = size.knob_w * rs.s;
    const kx = if (value.*) r.x + r.w - kw - inset else r.x + inset;
    const knob: dvui.Rect.Physical = .{ .x = kx, .y = r.y + inset, .w = kw, .h = kh };
    knob.fill(.all(kh / 2), .{ .color = T.white, .fade = 1 });
    if (b.clicked()) {
        value.* = !value.*;
        return true;
    }
    return false;
}

/// `Stepper(label, value:in:step:)`: el texto y los botones − / +. Devuelve true si ha cambiado.
pub fn stepper(src: Src, label: []const u8, value: *f64, min: f64, max: f64, step: f64, opts: Options) bool {
    return stepperFont(src, label, T.font(13, .semibold), value, min, max, step, opts);
}

/// `stepper` con otra fuente para el texto.
pub fn stepperFont(src: Src, label: []const u8, font: dvui.Font, value: *f64, min: f64, max: f64, step: f64, opts: Options) bool {
    var row = hstack(src, (Options{ .gravity_y = 0.5 }).override(opts));
    defer row.deinit();
    dvui.labelNoFmt(@src(), label, .{}, .{ .font = font, .color_text = T.text_primary, .gravity_y = 0.5, .padding = .{}, .margin = .{} });
    gap(@src(), 6, 1);
    // Control de macOS: cajita gris con ⌃ arriba (suma) y ⌄ abajo (resta).
    var box = vstack(@src(), .{ .background = true, .color_fill = T.alpha(T.text_primary, 0.08), .corner_radius = Rect.all(5), .min_size_content = .{ .w = 16, .h = 23 }, .max_size_content = .size(.{ .w = 16, .h = 23 }), .gravity_y = 0.5 });
    defer box.deinit();
    var changed = false;
    const items = [_]struct { icon: []const u8, delta: f64 }{ .{ .icon = "chevron-up", .delta = step }, .{ .icon = "chevron-down", .delta = -step } };
    for (items, 0..) |it, i| {
        const enabled = if (it.delta < 0) value.* > min + 1e-9 else value.* < max - 1e-9;
        const prev = dvui.alpha(if (enabled) 1 else 0.35);
        var b = pressable(@src(), .{ .id_extra = i, .expand = .horizontal, .min_size_content = .{ .w = 16, .h = 11.5 }, .background = true, .color_fill = T.clear, .color_fill_hover = T.clear, .color_fill_press = T.field_border, .corner_radius = Rect.all(5) });
        icon(@src(), it.icon, 10, T.text_secondary, .{ .gravity_x = 0.5, .gravity_y = if (i == 0) 0.8 else 0.2 });
        if (b.clicked() and enabled) {
            value.* = std.math.clamp(value.* + it.delta, min, max);
            changed = true;
        }
        b.deinit();
        dvui.alphaSet(prev);
    }
    return changed;
}

/// Deslizador como el de macOS: pista gris fina, la parte recorrida en `tint` y perilla blanca redonda.
pub fn slider(src: Src, value: *f64, min: f64, max: f64, w: f32, tint: ?Color, opts: Options) bool {
    var b = hstack(src, (Options{ .min_size_content = .{ .w = w, .h = 20 }, .max_size_content = .size(.{ .w = w, .h = 20 }), .gravity_y = 0.5 }).override(opts));
    defer b.deinit();
    const rs = b.data().contentRectScale();
    const sc = rs.s;
    // Slider de macOS 26: pista de 6 pt y botón en píldora de 20×15.
    const knob = 20 * sc;
    const knob_h = 15 * sc;
    const track: dvui.Rect.Physical = .{ .x = rs.r.x + knob / 2, .y = rs.r.y + rs.r.h / 2 - 3 * sc, .w = rs.r.w - knob, .h = 6 * sc };
    var changed = false;
    const id = b.data().id;
    for (dvui.events()) |*e| {
        if (e.evt != .mouse) continue;
        const m = e.evt.mouse;
        const captured = dvui.captured(id);
        var p: ?f32 = null;
        if (m.action == .press and m.button.pointer() and rs.r.contains(m.p)) {
            e.handle(@src(), b.data());
            dvui.captureMouse(b.data(), e.num);
            p = m.p.x;
        } else if (m.action == .motion and captured) {
            e.handle(@src(), b.data());
            p = m.p.x;
        } else if (m.action == .release and captured) {
            e.handle(@src(), b.data());
            dvui.captureMouse(null, e.num);
        }
        if (p) |x| {
            const f = std.math.clamp((x - track.x) / @max(track.w, 1), 0, 1);
            value.* = min + @as(f64, f) * (max - min);
            changed = true;
        }
    }
    // La pista ocupa todo el ancho; el botón recorre `track` (no se sale por los extremos).
    const full: dvui.Rect.Physical = .{ .x = rs.r.x, .y = track.y, .w = rs.r.w, .h = track.h };
    full.fill(.all(3 * sc), .{ .color = T.alpha(T.text_primary, 0.1), .fade = 1 });
    const f: f32 = @floatCast(std.math.clamp((value.* - min) / (max - min), 0, 1));
    if (tint) |c| {
        const done: dvui.Rect.Physical = .{ .x = full.x, .y = track.y, .w = knob / 2 + track.w * f, .h = track.h };
        done.fill(.all(3 * sc), .{ .color = c, .fade = 1 });
    }
    const k: dvui.Rect.Physical = .{ .x = track.x + track.w * f - knob / 2, .y = rs.r.y + rs.r.h / 2 - knob_h / 2, .w = knob, .h = knob_h };
    // Sombra suave en lugar de borde.
    k.offsetPoint(.{ .y = 1 * sc }).fill(.all(knob_h / 2), .{ .color = T.alpha(T.text_primary, 0.12), .fade = 3 * sc });
    k.fill(.all(knob_h / 2), .{ .color = T.white, .fade = 1 });
    if (changed) dvui.refresh(null, @src(), null);
    return changed;
}

/// Dibuja un icono en un rectángulo de pantalla (para lienzos dibujados a mano).
pub fn drawIcon(name: []const u8, r: dvui.Rect.Physical, scale: f32, color: Color) void {
    const tvg = tvgFor(name);
    if (tvg.len == 0) return;
    const filled = std.mem.endsWith(u8, name, "-fill");
    const key = fmt("{s}#{x}{x}{x}{x}", .{ name, color.r, color.g, color.b, color.a });
    dvui.renderIcon(key, tvg, .{ .r = r, .s = scale }, .{}, .{ .fill_color = if (filled) color else T.clear, .stroke_color = color }) catch {};
}
