//! Paso Guion: sinopsis y bloques divididos en segmentos para ElevenLabs. StoryView.swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const text = @import("../core/text.zig");
const writer = @import("../services/writer.zig");
const modals = @import("modals.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;

var shows_raw = false;
var confirms_regenerate = false;
/// Lo último copiado ("all" o el id del segmento) y cuándo (ms).
var copied_buf: [64]u8 = undefined;
var copied: []const u8 = "";
var copied_at: i64 = 0;

fn isCopied(id: []const u8) bool {
    return copied.len > 0 and std.mem.eql(u8, copied, id);
}

fn copy(str: []const u8, id: []const u8) void {
    dvui.clipboardTextSet(str);
    const n = @min(id.len, copied_buf.len);
    @memcpy(copied_buf[0..n], id[0..n]);
    copied = copied_buf[0..n];
    copied_at = std.time.milliTimestamp();
}

pub fn view(p: *model.Project, story: *model.Story) void {
    _ = p;
    const s = &app.state;
    if (copied.len > 0) {
        if (std.time.milliTimestamp() - copied_at > 1500) copied = "" else dvui.refresh(null, @src(), null);
    }
    const doc = story.doc();
    toolbar(story, doc);

    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = kit.column(@src(), 820, Rect.all(24), .{});
    defer col.deinit();

    const segment_size = writer.segmentSize(&s.prefs);
    var first = true;
    if (story.wasTruncated) {
        notice(@src(), "triangle-alert-fill", T.layer, "El guion está incompleto: la IA se detuvo antes de @FIN, normalmente por el límite de tokens. Súbelo en Ajustes → AI Provider y genera de nuevo.", .{});
        first = false;
    }
    if (doc.segmentSize != segment_size) {
        if (!first) kit.gap(@src(), 1, 18);
        first = false;
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        notice(@src(), "scissors", T.accent, kit.fmt("Segmentado a {s} caracteres; el ajuste actual es {s}.", .{ text.thousands(&b1, @intCast(@max(doc.segmentSize, 0))), text.thousands(&b2, @intCast(@max(segment_size, 0))) }), .{ .expand = .horizontal });
        kit.gap(@src(), 12, 1);
        if (kit.button(@src(), .compact, "Volver a segmentar", .{}, .{ .gravity_y = 0.5 })) {
            if (doc.resegmented(s.alloc(), segment_size)) |d| {
                story.document = d;
                s.changed();
            } else |_| {}
        }
    }
    if (!first) kit.gap(@src(), 1, 18);
    overview(story, doc);

    if (shows_raw) {
        kit.gap(@src(), 1, 18);
        var c = kit.card(@src(), .{ .padding = Rect.all(20) });
        defer c.deinit();
        var tl = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .background = false, .padding = .{}, .margin = .{}, .expand = .horizontal });
        tl.addText(story.script, .{ .font = T.mono(13, false), .color_text = T.text_primary });
        tl.deinit();
    } else {
        for (doc.blocks, 0..) |b, i| {
            kit.gap(@src(), 1, 18);
            blockCard(b, doc.segmentSize, i);
        }
    }

    if (confirms_regenerate) {
        switch (modals.confirm(@src(), "¿Generar un guion nuevo?", "El guion de este proyecto (y sus versiones en otros idiomas) se reemplazará.", "Generar de nuevo")) {
            .none => {},
            .cancel => confirms_regenerate = false,
            .confirm => {
                confirms_regenerate = false;
                s.modal = .generate;
            },
        }
    }
}

fn toolbar(story: *model.Story, doc: script.Document) void {
    const s = &app.state;
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 60 }, .max_size_content = .height(60) });
        defer row.deinit();
        if (kit.segmented(@src(), &.{ "Bloques", "Texto" }, if (shows_raw) 1 else 0, .{ .gravity_y = 0.5 })) |i| shows_raw = i == 1;
        kit.spacer(@src());
        kit.gap(@src(), 12, 1);
        const all_copied = isCopied("all");
        if (kit.button(@src(), .compact, if (all_copied) "Copiado" else "Copiar narración", .{ .icon = if (all_copied) "check" else "copy" }, .{ .gravity_y = 0.5 })) {
            copy(doc.narration(kit.frameAlloc()) catch "", "all");
        }
        if (!story.isTranslation()) {
            kit.gap(@src(), 8, 1);
            if (kit.button(@src(), .compact, "Nuevo guion", .{ .icon = "sparkles" }, .{ .gravity_y = 0.5 })) confirms_regenerate = true;
        }
        kit.gap(@src(), 8, 1);
        if (kit.button(@src(), .primary, "Siguiente: Voz", .{ .icon = "arrow-right" }, .{ .gravity_y = 0.5 })) s.setStep(.voice);
    }
    kit.divider(@src(), .{});
}

/// Aviso con icono de color sobre tarjeta gris.
pub fn notice(src: Src, icon_name: []const u8, color: dvui.Color, str: []const u8, opts: dvui.Options) void {
    var c = kit.card(src, (dvui.Options{ .padding = Rect.all(12), .corner_radius = Rect.all(14) }).override(opts));
    defer c.deinit();
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.iconTile(@src(), icon_name, color, 24, .{});
    kit.gap(@src(), 10, 1);
    kit.paragraph(@src(), str, 13, .regular, T.text_primary, .{ .gravity_y = 0.5 });
}

pub fn genreBadge(src: Src, genre: []const u8) void {
    var b = kit.hstack(src, .{ .background = true, .color_fill = T.ink, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .w = 10 }, .min_size_content = .{ .w = 0, .h = 26 }, .max_size_content = .height(26), .gravity_y = 0.5 });
    defer b.deinit();
    kit.text(@src(), genre, 12, .semibold, T.white, .{ .gravity_y = 0.5 });
}

fn overview(story: *model.Story, doc: script.Document) void {
    var c = kit.card(@src(), .{ .padding = Rect.all(22), .corner_radius = Rect.all(12) });
    defer c.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        if (story.genre.len > 0) genreBadge(@src(), story.genre);
        if (writer.Language.fromCode(story.language)) |lang| {
            kit.gap(@src(), 8, 1);
            var b = kit.hstack(@src(), .{ .background = true, .color_fill = T.content, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .w = 10 }, .min_size_content = .{ .w = 0, .h = 26 }, .max_size_content = .height(26), .gravity_y = 0.5 });
            defer b.deinit();
            kit.icon(@src(), "globe", 12, T.accent, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 6, 1);
            kit.text(@src(), kit.fmt("Versión · {s}", .{lang.title()}), 12, .semibold, T.accent, .{ .gravity_y = 0.5 });
        }
        kit.spacer(@src());
        if (story.providerName.len > 0) kit.text(@src(), kit.fmt("{s} · {s}", .{ story.providerName, story.model }), 11, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    }
    kit.gap(@src(), 1, 16);
    kit.paragraph(@src(), story.displayTitle(), 26, .bold, T.text_primary, .{});
    if (doc.synopsis.len > 0) {
        kit.gap(@src(), 1, 16);
        var tl = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .background = false, .padding = .{}, .margin = .{}, .expand = .horizontal });
        tl.addText(doc.synopsis, .{ .font = T.fontSpaced(15, .regular, 3), .color_text = T.text_secondary });
        tl.deinit();
    }
    kit.gap(@src(), 1, 16);
    {
        var card = dvui.box(@src(), .{ .dir = .horizontal, .equal_space = true }, .{ .expand = .horizontal, .background = true, .color_fill = T.content, .corner_radius = Rect.all(T.card_radius), .padding = Rect.all(16), .margin = .{} });
        defer card.deinit();
        const words = doc.wordCount(kit.frameAlloc()) catch 0;
        const counts = doc.counts();
        const minutes: i64 = @max(1, @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(words)) / @as(f64, @floatFromInt(script.Plan.words_per_minute)) + counts.pause_seconds / 60))));
        var wb: [32]u8 = undefined;
        kit.statValue(@src(), "Duración", kit.fmt("~{d} min", .{minutes}), 20, .{ .expand = .horizontal, .id_extra = 0 });
        kit.statValue(@src(), "Bloques", kit.fmt("{d}", .{doc.blocks.len}), 20, .{ .expand = .horizontal, .id_extra = 1 });
        kit.statValue(@src(), "Palabras", text.thousands(&wb, words), 20, .{ .expand = .horizontal, .id_extra = 2 });
        kit.statValue(@src(), "Pausas", kit.fmt("{d}", .{counts.pauses}), 20, .{ .expand = .horizontal, .id_extra = 3 });
        kit.statValue(@src(), "Preguntas", kit.fmt("{d}", .{counts.questions}), 20, .{ .expand = .horizontal, .id_extra = 4 });
    }
}

fn blockCard(b: script.Block, limit: i64, index: usize) void {
    var c = kit.card(@src(), .{ .id_extra = index, .padding = Rect.all(14), .corner_radius = Rect.all(12) });
    defer c.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 4, .w = 4 } });
        defer row.deinit();
        {
            var n = kit.hstack(@src(), .{ .background = true, .color_fill = T.ink, .corner_radius = Rect.all(8), .min_size_content = .{ .w = 26, .h = 26 }, .max_size_content = .size(.{ .w = 26, .h = 26 }), .gravity_y = 0.5 });
            defer n.deinit();
            kit.text(@src(), kit.fmt("{d}", .{b.index}), 12, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        }
        kit.gap(@src(), 10, 1);
        var v = kit.vstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
        defer v.deinit();
        kit.text(@src(), if (b.title.len == 0) kit.fmt("Bloque {d}", .{b.index}) else b.title, 16, .bold, T.text_primary, .{});
        if (b.summary.len > 0) {
            kit.gap(@src(), 1, 1);
            kit.paragraph(@src(), b.summary, 12, .regular, T.text_muted, .{});
        }
    }
    for (b.segments, 0..) |seg, i| {
        kit.gap(@src(), 1, 10);
        switch (seg.kind) {
            .pause => pausePill(seg, i),
            .effect => effectPill(seg, i),
            .narration => segmentRow(b.index, seg, limit, i),
        }
    }
}

/// Texto con las etiquetas de ElevenLabs ([whispers], [sighs]…) en color y monoespaciadas.
pub fn highlighted(src: Src, str: []const u8, size: f32, line_spacing: f32, opts: dvui.Options) void {
    var tl = dvui.textLayout(src, .{ .break_lines = true }, (dvui.Options{ .background = false, .padding = .{}, .margin = .{}, .expand = .horizontal }).override(opts));
    defer tl.deinit();
    const body = T.fontSpaced(size, .regular, line_spacing);
    var tag = T.mono(size - 2, true);
    tag.line_height_factor = body.line_height_factor * size / (size - 2);
    var i: usize = 0;
    var start: usize = 0;
    while (i < str.len) {
        if (str[i] == '[') {
            if (std.mem.indexOfAnyPos(u8, str, i + 1, "]\n")) |j| if (str[j] == ']' and j - i - 1 >= 1 and j - i - 1 <= 80) {
                if (i > start) tl.addText(str[start..i], .{ .font = body, .color_text = T.text_primary });
                tl.addText(str[i .. j + 1], .{ .font = tag, .color_text = T.pause });
                i = j + 1;
                start = i;
                continue;
            };
        }
        i += 1;
    }
    if (start < str.len) tl.addText(str[start..], .{ .font = body, .color_text = T.text_primary });
}

fn segmentRow(block_index: i64, seg: script.Segment, limit: i64, index: usize) void {
    var c = kit.vstack(@src(), .{ .id_extra = index, .expand = .horizontal, .background = true, .color_fill = T.content, .corner_radius = Rect.all(10), .padding = Rect.all(16) });
    defer c.deinit();
    const hovered = c.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt);
    highlighted(@src(), seg.text, 15, 5, .{});
    kit.gap(@src(), 1, 8);
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.text(@src(), kit.fmt("{d}.{d}", .{ block_index, seg.index }), 11, .semibold, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 8, 1);
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    kit.text(@src(), kit.fmt("{s} / {s}", .{ text.thousands(&b1, text.charCount(seg.text)), text.thousands(&b2, @intCast(@max(limit, 0))) }), 11, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    kit.spacer(@src());
    const done = isCopied(seg.id);
    const prev = dvui.alpha(if (hovered or done) 1 else 0);
    defer dvui.alphaSet(prev);
    var b = kit.pressable(@src(), .{ .gravity_y = 0.5 });
    defer b.deinit();
    var r = kit.hstack(@src(), .{});
    defer r.deinit();
    const color = if (done) T.create else T.accent;
    kit.icon(@src(), if (done) "check" else "copy", 11, color, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 5, 1);
    kit.text(@src(), if (done) "Copiado" else "Copiar", 11, .semibold, color, .{ .gravity_y = 0.5 });
    if (b.clicked()) copy(seg.text, seg.id);
}

fn pill(icon_name: []const u8, color: dvui.Color, title: []const u8, detail: []const u8, index: usize) void {
    var outer = kit.hstack(@src(), .{ .id_extra = index, .padding = .{ .x = 12 } });
    defer outer.deinit();
    var p = kit.hstack(@src(), .{ .background = true, .color_fill = T.content, .corner_radius = Rect.all(8), .padding = .{ .x = 5, .w = 14 }, .min_size_content = .{ .w = 0, .h = 32 }, .max_size_content = .height(32) });
    defer p.deinit();
    kit.iconTile(@src(), icon_name, color, 22, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 8, 1);
    kit.text(@src(), title, 12, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
    if (detail.len > 0) {
        kit.gap(@src(), 8, 1);
        kit.text(@src(), detail, 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    }
}

fn pausePill(seg: script.Segment, index: usize) void {
    var buf: [32]u8 = undefined;
    const q = seg.isQuestionPause();
    pill(if (q) "questionmark" else "pause-fill", if (q) T.question else T.pause, kit.fmt("{s} · {s}", .{ if (q) "Pregunta" else "Pausa", text.formatSeconds(&buf, seg.pauseDuration orelse 3) }), seg.text, index);
}

fn effectPill(seg: script.Segment, index: usize) void {
    var buf: [32]u8 = undefined;
    const title = if (seg.effectDuration) |d| kit.fmt("Sonido · {s}", .{text.formatSeconds(&buf, d)}) else "Sonido";
    pill("volume-2-fill", T.effect, title, seg.text, index);
}
