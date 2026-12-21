//! Paleta, formas y tipografía (réplica de Shared/Theme.swift).
const std = @import("std");
const dvui = @import("dvui");
const assets = @import("assets");

const Color = dvui.Color;

pub fn hex(comptime v: u32) Color {
    return .{ .r = @intCast((v >> 16) & 0xFF), .g = @intCast((v >> 8) & 0xFF), .b = @intCast(v & 0xFF), .a = 0xFF };
}

pub fn alpha(c: Color, a: f32) Color {
    var r = c;
    r.a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * std.math.clamp(a, 0, 1)));
    return r;
}

/// Mezcla `c` con blanco (t = 0 → c, t = 1 → blanco): sustituye a la opacidad sobre fondos blancos.
pub fn tint(c: Color, t: f32) Color {
    const f = struct {
        fn mix(x: u8, y: u8, k: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * (1 - k) + @as(f32, @floatFromInt(y)) * k));
        }
    };
    return .{ .r = f.mix(c.r, 255, t), .g = f.mix(c.g, 255, t), .b = f.mix(c.b, 255, t), .a = c.a };
}

// MARK: Superficies
pub const canvas = hex(0xF3F3F3);
pub const content = hex(0xFFFFFF);
pub const surface = hex(0xF6F6F6);
pub const surface_strong = hex(0xEEEEEE);
pub const field = hex(0xF4F4F4);
pub const field_border = hex(0xE4E4E4);
pub const hover = hex(0xF0F0F0);
pub const selected = hex(0xE9E9E9);
pub const button = hex(0xF1F1F1);
pub const divider = hex(0xEDEDED);

// MARK: Texto
pub const text_primary = hex(0x1C1C1E);
pub const text_secondary = hex(0x55555B);
pub const text_muted = hex(0x8A8A90);

// MARK: Acciones
pub const ink = hex(0x1F1F21);
pub const accent = hex(0x2F7CF6);
pub const create = hex(0x30C25A);
pub const active_fill = hex(0xE4EEFF);
pub const active_text = hex(0x1D5FD6);
pub const danger = hex(0xF0443A);
pub const warning = hex(0xE8A317);

// MARK: Tipos de contenido
pub const voice = hex(0x2F7CF6);
pub const pause = hex(0x7B6CF6);
pub const effect = hex(0x30C25A);
pub const question = hex(0xF2559A);
pub const layer = hex(0xF26B2A);
pub const video = hex(0xF0443A);
pub const publish = hex(0x14B8A6);

pub const white = hex(0xFFFFFF);
pub const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

// MARK: Forma
pub const panel_radius: f32 = 14;
pub const card_radius: f32 = 12;
pub const inner_radius: f32 = 8;

/// Colores de los proyectos (como `Project.color`: indigo, purple, pink, orange, teal, blue, mint, red).
pub const project_palette = [_]Color{
    hex(0x5856D6), hex(0xAF52DE), hex(0xFF2D55), hex(0xFF9500),
    hex(0x30B0C7), hex(0x007AFF), hex(0x00C7BE), hex(0xFF3B30),
};

// MARK: Tipografía

pub const Weight = enum { regular, medium, semibold, bold };

/// Altura de la M de Inter respecto al tamaño en puntos (dvui mide las fuentes por la M).
const cap_height: f32 = 0.727;

/// Tamaño para dvui. dvui redondea hacia abajo los píxeles de la fuente (13 pt → 18,9 px → 18, un 5 % menos;
/// 22 pt → 31,99 px → 31). Se fija el píxel entero más cercano por debajo con 0,1 px de margen (pantalla Retina, ×2).
fn px(size: f32) f32 {
    return (@floor(size * cap_height * 2 + 0.1) + 0.01) / 2;
}

/// Fuente como `.system(size:weight:)` de SwiftUI.
pub fn font(size: f32, weight: Weight) dvui.Font {
    const family = switch (weight) {
        .regular => "Inter",
        .medium => "Inter Medium",
        .semibold => "Inter SemiBold",
        .bold => "Inter Bold",
    };
    return dvui.Font.find(.{ .family = family, .size = px(size), .line_height_factor = line_factor });
}

const fonts: []const dvui.Font.Source = &.{
    .{ .family = dvui.Font.array("Inter"), .bytes = assets.inter_regular },
    .{ .family = dvui.Font.array("Inter Medium"), .bytes = assets.inter_medium },
    .{ .family = dvui.Font.array("Inter SemiBold"), .bytes = assets.inter_semibold },
    .{ .family = dvui.Font.array("Inter Bold"), .bytes = assets.inter_bold },
    .{ .family = dvui.Font.array("Inter"), .weight = .bold, .bytes = assets.inter_bold },
    .{ .family = dvui.Font.array("Inter Italic"), .bytes = assets.inter_italic },
    .{ .family = dvui.Font.array("Hack"), .bytes = assets.hack_regular },
    .{ .family = dvui.Font.array("Hack Bold"), .bytes = assets.hack_bold },
};

/// Con factor 1, dvui da a Inter líneas de 1,175 × tamaño; SwiftUI (SF) usa ~1,26 × tamaño.
const inter_line: f32 = 1.175;
const line_factor: f32 = 1.26 / inter_line;

/// Fuente con interlineado propio (`.lineSpacing(x)`).
pub fn fontSpaced(size: f32, weight: Weight, line_spacing: f32) dvui.Font {
    var f = font(size, weight);
    f.line_height_factor = line_factor + line_spacing / (size * inter_line);
    return f;
}

/// Cursiva (`.italic()`), peso regular.
pub fn italic(size: f32) dvui.Font {
    return dvui.Font.find(.{ .family = "Inter Italic", .size = px(size), .line_height_factor = line_factor });
}

/// Monoespaciada (`design: .monospaced`): Hack, regular o negrita.
pub fn mono(size: f32, bold: bool) dvui.Font {
    return dvui.Font.find(.{ .family = if (bold) "Hack Bold" else "Hack", .size = px(size), .line_height_factor = line_factor });
}

/// Tema de dvui con la paleta de Sumaki (modo claro, sin sombras ni bordes por defecto).
pub fn dvuiTheme() dvui.Theme {
    return .{
        .name = "Sumaki",
        .dark = false,
        .embedded_fonts = fonts,
        .font_body = font(13, .regular),
        .font_heading = font(13, .semibold),
        .font_title = font(20, .bold),
        .font_mono = font(13, .regular),
        .focus = alpha(accent, 0.0),
        .fill = content,
        .fill_hover = hover,
        .fill_press = selected,
        .text = text_primary,
        .text_select = hex(0xC8DCFF),
        .border = divider,
        .control = .{ .fill = button, .fill_hover = hover, .fill_press = selected, .text = text_primary },
        .window = .{ .fill = canvas },
        .highlight = .{ .fill = active_fill, .fill_hover = active_fill, .fill_press = active_fill, .text = active_text, .border = active_text },
        .err = .{ .fill = danger, .text = white, .border = danger },
    };
}
