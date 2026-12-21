//! Paso Sonido: la capa completa, pensada para cientos de efectos (SoundLayerViews.swift).
//! Arriba, el control (dirigir con IA, generar, volúmenes, filtros, biblia, avisos);
//! abajo, cada bloque con su texto, las palabras donde suena algo y los efectos agrupados por frase y pausa.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const text = @import("../core/text.zig");
const studio = @import("../studio/studio.zig");
const layer = @import("../studio/layer.zig");
const studio_view = @import("studio.zig");
const modals = @import("modals.zig");

const Rect = dvui.Rect;
const Clip = studio.Clip;
const LayerCue = model.LayerCue;

const Filter = enum {
    all,
    pending,
    ambience,
    pauses,
    errors,

    fn title(f: Filter) []const u8 {
        return switch (f) {
            .all => "Todos",
            .pending => "Pendientes",
            .ambience => "Ambiente",
            .pauses => "En pausas",
            .errors => "Con error",
        };
    }
};

var filter: Filter = .all;
var search: std.ArrayList(u8) = .empty;
var expanded: std.AutoHashMapUnmanaged(i64, void) = .empty;
var expanded_story: [64]u8 = undefined;
var expanded_story_len: usize = 0;
var shows_bible = false;
var shows_notes = false;
var scroll: dvui.ScrollInfo = .{};
var last_selected: [64]u8 = undefined;
var last_selected_len: usize = 0;

/// Efecto en edición (uno a la vez) y su borrador.
var edit_id: std.ArrayList(u8) = .empty;
var draft_label: std.ArrayList(u8) = .empty;
var draft_prompt: std.ArrayList(u8) = .empty;
var draft: LayerCue = .{ .id = "", .anchorId = "" };
var confirm_remove: std.ArrayList(u8) = .empty;
/// Biblia en edición.
var editing_bible = false;
var bible_draft: std.ArrayList(u8) = .empty;

fn fa() std.mem.Allocator {
    return kit.fieldAllocator();
}

fn setList(list: *std.ArrayList(u8), str: []const u8) void {
    list.clearRetainingCapacity();
    list.appendSlice(fa(), str) catch {};
}

/// Lo que necesitan las filas: clips colocados (por id) y la voz de cada segmento (su primer trozo).
const Ctx = struct {
    s: *model.Story,
    l: studio.Layout,
    placed: std.StringHashMapUnmanaged(Clip),
    anchors: std.StringHashMapUnmanaged(Clip),
};

pub fn view(s: *model.Story, l: studio.Layout) void {
    const a = kit.frameAlloc();
    var ctx: Ctx = .{ .s = s, .l = l, .placed = .empty, .anchors = .empty };
    for (l.layer) |c| if (!ctx.placed.contains(c.seg.id)) ctx.placed.put(a, c.seg.id, c) catch {};
    for (l.clips) |c| if (c.part == 0 and !ctx.anchors.contains(c.seg.id)) ctx.anchors.put(a, c.seg.id, c) catch {};

    // Al abrir otro guion, se despliega el primer bloque.
    if (!(expanded_story_len == s.id.len and std.mem.eql(u8, expanded_story[0..expanded_story_len], s.id[0..@min(s.id.len, expanded_story.len)]))) {
        const n = @min(s.id.len, expanded_story.len);
        @memcpy(expanded_story[0..n], s.id[0..n]);
        expanded_story_len = n;
        expanded.clearRetainingCapacity();
        const blocks = s.doc().blocks;
        if (blocks.len > 0) expanded.put(fa(), blocks[0].index, {}) catch {};
    }

    var outer = kit.vstack(@src(), .{ .expand = .both });
    defer outer.deinit();
    controlBar(&ctx);
    kit.divider(@src(), .{});

    // Un efecto elegido en la línea de tiempo: abre su bloque y lo muestra.
    const sel = studio.st.selected orelse "";
    const changed = !(sel.len == last_selected_len and std.mem.eql(u8, last_selected[0..last_selected_len], sel[0..@min(sel.len, last_selected.len)]));
    var scroll_to: ?[]const u8 = null;
    if (changed) {
        const n = @min(sel.len, last_selected.len);
        @memcpy(last_selected[0..n], sel[0..n]);
        last_selected_len = n;
        if (s.findCue(sel)) |cue| {
            for (s.doc().blocks) |b| for (b.segments) |seg| if (std.mem.eql(u8, seg.id, cue.anchorId)) {
                expanded.put(fa(), b.index, {}) catch {};
            };
            scroll_to = sel;
        }
    }

    var sa = dvui.scrollArea(@src(), .{ .scroll_info = &scroll }, .{ .expand = .both, .background = false });
    defer sa.deinit();
    var col = kit.column(@src(), 980, Rect.all(20), .{});
    defer col.deinit();
    var first = true;
    const sep = struct {
        fn f(first_: *bool) void {
            if (!first_.*) kit.gap(@src(), 1, 14);
            first_.* = false;
        }
    }.f;
    if (layer.pausedBlocks(s).len > 0) {
        sep(&first);
        pausedLayerCard(s);
    }
    if (layer.progressText() != null or layer.error_message != null or layer.notes.items.len > 0) {
        sep(&first);
        pipelineCard();
    }
    if (s.soundBible.len > 0) {
        sep(&first);
        bibleCard(s);
    }
    if (s.soundLayer.len == 0 and layer.progressText() == null) {
        sep(&first);
        const c = studio.counts(s, kit.frameAlloc());
        _ = kit.emptyState(@src(), "layers", T.layer, "Aún no hay capa de sonido", if (c.voice_ready == 0)
            "Primero genera la voz en el paso Voz: los sonidos se colocan palabra a palabra."
        else
            "Pulsa «Dirigir sonido con IA». Una cadena de IAs (biblia de la escena, director, revisor, mezclador y redactor de prompts) creará el ambiente y todos los efectos, palabra a palabra, y decidirá las pausas.", null, .{ .min_size_content = .{ .w = 10, .h = 320 }, .expand = .horizontal });
    }
    for (s.doc().blocks, 0..) |b, i| {
        sep(&first);
        blockSection(&ctx, b, i, scroll_to);
    }
    removeConfirmation();
}

fn matches(s: *model.Story, cue: LayerCue) bool {
    const q = std.mem.trim(u8, search.items, " ");
    if (q.len > 0 and !containsFold(cue.label, q) and !containsFold(cue.prompt, q)) return false;
    return switch (filter) {
        .all => true,
        .pending => blk: {
            const seg = cue.segment(kit.frameAlloc()) catch break :blk false;
            const st = studio.status(s, seg, kit.frameAlloc());
            break :blk st == .missing or st == .outdated;
        },
        .ambience => cue.isAmbient(),
        .pauses => cue.wordIndex == null,
        .errors => studio.errorFor(cue.id) != null,
    };
}

fn containsFold(hay: []const u8, needle: []const u8) bool {
    const a = kit.frameAlloc();
    const h = text.foldUpper(a, hay) catch return false;
    const n = text.foldUpper(a, needle) catch return false;
    return std.mem.indexOf(u8, h, n) != null;
}

// MARK: - Barra de control

fn controlBar(ctx: *Ctx) void {
    const s = ctx.s;
    const a = kit.frameAlloc();
    const c = studio.counts(s, a);
    const total = s.soundLayer.len;
    const pending = c.pending_layer;
    var v = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .y = 12, .w = 20, .h = 12 } });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        const creating = layer.isCreating();
        {
            const b = kit.button(@src(), .primary, if (total == 0) "Dirigir sonido con IA" else "Volver a dirigir todo", .{ .icon = "wand-sparkles", .tint = if (total == 0) T.layer else T.ink, .enabled = !creating and c.voice_ready > 0 }, .{ .gravity_y = 0.5 });
            if (b) layer.create(null);
        }
        if (creating) {
            kit.gap(@src(), 10, 1);
            if (kit.button(@src(), .compact, "Pausar", .{ .icon = "pause-fill" }, .{ .gravity_y = 0.5 })) layer.pause();
            kit.gap(@src(), 10, 1);
            if (kit.button(@src(), .compact, "Detener", .{ .icon = "square-fill" }, .{ .gravity_y = 0.5 })) layer.cancel();
        }
        if (studio.st.batch != null) {
            kit.gap(@src(), 10, 1);
            studio_view.batchControls(T.layer);
        } else if (pending > 0) {
            kit.gap(@src(), 10, 1);
            const paused = studio.st.paused_batch == .layer;
            if (kit.button(@src(), .compact, kit.fmt("{s} ({d})", .{ if (paused) "Reanudar sonidos" else "Generar sonidos", pending }), .{ .icon = if (paused) "play-fill" else "layers" }, .{ .gravity_y = 0.5 })) studio.generatePendingLayer(null);
        }
        kit.spacer(@src());
        kit.gap(@src(), 8, 1);
        var lv = studio.layerVolume();
        if (volume("Efectos", &lv, 0)) studio.setLayerVolume(lv);
        kit.gap(@src(), 10, 1);
        var av = studio.ambienceVolume();
        if (volume("Ambiente", &av, 1)) studio.setAmbienceVolume(av);
    }
    kit.gap(@src(), 1, 10);
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        {
            var field = kit.hstack(@src(), .{ .background = true, .color_fill = T.surface, .corner_radius = Rect.all(8), .padding = .{ .x = 12, .w = 12 }, .min_size_content = .{ .w = 320, .h = 32 }, .max_size_content = .size(.{ .w = 320, .h = 32 }), .gravity_y = 0.5 });
            defer field.deinit();
            kit.icon(@src(), "search", 13, T.text_muted, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 6, 1);
            var te = kit.textField(@src(), &search, "Buscar sonido", 13, .{ .expand = .horizontal, .background = false, .border = .{}, .padding = .{}, .gravity_y = 0.5 });
            te.deinit();
        }
        kit.spacer(@src());
        const titles = [_][]const u8{ "Todos", "Pendientes", "Ambiente", "En pausas", "Con error" };
        if (kit.segmented(@src(), &titles, @intFromEnum(filter), .{ .gravity_y = 0.5 })) |i| filter = @enumFromInt(i);
    }
}

fn volume(title: []const u8, value: *f64, id: usize) bool {
    var row = kit.hstack(@src(), .{ .id_extra = id, .gravity_y = 0.5 });
    defer row.deinit();
    kit.text(@src(), title, 12, .medium, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 6, 1);
    const changed = kit.slider(@src(), value, 0, 1.5, 100, T.ink, .{});
    kit.gap(@src(), 6, 1);
    kit.text(@src(), kit.fmt("{d}%", .{@as(i64, @intFromFloat(@round(value.* * 100)))}), 11, .regular, T.text_muted, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 36, .h = 1 } });
    return changed;
}

// MARK: - Tarjetas

fn cardOpts() dvui.Options {
    return .{ .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(12), .padding = Rect.all(16) };
}

/// Dirección en pausa (o cortada por un error): se reanuda desde el bloque pendiente.
fn pausedLayerCard(s: *model.Story) void {
    const blocks = layer.pausedBlocks(s);
    var row = kit.hstack(@src(), cardOpts().override(.{ .padding = Rect.all(14) }));
    defer row.deinit();
    kit.iconTile(@src(), "pause-fill", T.layer, 28, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 12, 1);
    {
        var v = kit.vstack(@src(), .{ .gravity_y = 0.5 });
        defer v.deinit();
        kit.text(@src(), "Dirección de sonido en pausa", 14, .semibold, T.text_primary, .{});
        kit.gap(@src(), 1, 2);
        kit.text(@src(), if (blocks.len == 1) kit.fmt("Falta el bloque {d}.", .{blocks[0]}) else kit.fmt("Faltan {d} bloques (desde el {d}).", .{ blocks.len, blocks[0] }), 12, .regular, T.text_muted, .{});
    }
    kit.spacer(@src());
    if (kit.button(@src(), .compact, "Descartar", .{}, .{ .gravity_y = 0.5 })) layer.cancel();
    kit.gap(@src(), 12, 1);
    if (kit.button(@src(), .primary, "Reanudar", .{ .icon = "play-fill", .tint = T.layer, .enabled = !layer.isCreating() }, .{ .gravity_y = 0.5 })) layer.resumeQueue();
}

const stages = [_][2][]const u8{ .{ "Biblia", "biblia" }, .{ "Director", "director" }, .{ "Revisor", "revisor" }, .{ "Mezclador", "mezclador" }, .{ "Redactor", "redactor" } };

fn pipelineCard() void {
    var v = kit.vstack(@src(), cardOpts());
    defer v.deinit();
    if (layer.progressText()) |t| {
        const low = std.ascii.allocLowerString(kit.frameAlloc(), t) catch t;
        var current: ?usize = null;
        for (stages, 0..) |st, i| if (std.mem.indexOf(u8, low, st[1]) != null) {
            current = i;
        };
        {
            var row = kit.hstack(@src(), .{});
            defer row.deinit();
            kit.iconTile(@src(), "wand-sparkles", T.layer, 26, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 10, 1);
            kit.text(@src(), t, 13, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 10, 1);
            studio_view.spinner(14);
        }
        kit.gap(@src(), 1, 10);
        var row = kit.hstack(@src(), .{});
        defer row.deinit();
        for (stages, 0..) |st, i| {
            const state: u8 = if (current) |c| (if (i < c) 2 else if (i == c) 1 else 0) else 0;
            const fg = if (state == 1) T.white else if (state == 2) T.create else T.text_muted;
            var chip = kit.hstack(@src(), .{ .id_extra = i, .background = true, .color_fill = if (state == 1) T.ink else T.content, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .w = 10 }, .min_size_content = .{ .w = 1, .h = 26 }, .gravity_y = 0.5 });
            kit.icon(@src(), if (state == 2) "circle-check" else if (state == 1) "circle-dashed" else "circle", 11, fg, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 4, 1);
            kit.text(@src(), st[0], 11, .semibold, fg, .{ .gravity_y = 0.5 });
            chip.deinit();
            if (i < stages.len - 1) {
                kit.gap(@src(), 6, 1);
                kit.icon(@src(), "chevron-right", 9, T.text_muted, .{ .id_extra = i, .gravity_y = 0.5 });
                kit.gap(@src(), 6, 1);
            }
        }
    }
    if (layer.error_message) |e| {
        if (layer.progressText() != null) kit.gap(@src(), 1, 10);
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.icon(@src(), "triangle-alert-fill", 13, T.danger, .{});
        kit.gap(@src(), 6, 1);
        kit.paragraph(@src(), e, 13, .regular, T.danger, .{});
    }
    if (layer.notes.items.len > 0) {
        if (layer.progressText() != null or layer.error_message != null) kit.gap(@src(), 1, 10);
        disclosure(@src(), kit.fmt("{d} avisos del proceso", .{layer.notes.items.len}), &shows_notes, 12, .semibold, T.layer);
        if (shows_notes) {
            kit.gap(@src(), 1, 4);
            for (layer.notes.items, 0..) |n, i| {
                if (i > 0) kit.gap(@src(), 1, 4);
                kit.paragraph(@src(), kit.fmt("• {s}", .{n}), 12, .regular, T.text_muted, .{ .id_extra = i });
            }
        }
    }
}

/// Fila de DisclosureGroup: el chevron a la derecha y el título a la izquierda.
fn disclosure(src: std.builtin.SourceLocation, title: []const u8, open: *bool, size: f32, weight: T.Weight, color: dvui.Color) void {
    var b = kit.pressable(src, .{ .expand = .horizontal });
    defer b.deinit();
    if (b.clicked()) open.* = !open.*;
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.icon(@src(), if (open.*) "chevron-down" else "chevron-right", 11, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 6, 1);
    kit.text(@src(), title, size, weight, color, .{ .gravity_y = 0.5 });
}

fn bibleCard(s: *model.Story) void {
    var v = kit.vstack(@src(), cardOpts());
    defer v.deinit();
    {
        var b = kit.pressable(@src(), .{ .expand = .horizontal });
        defer b.deinit();
        if (b.clicked()) shows_bible = !shows_bible;
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.icon(@src(), if (shows_bible) "chevron-down" else "chevron-right", 11, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 6, 1);
        kit.iconTile(@src(), "book", T.pause, 26, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "Biblia de la escena", 14, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 10, 1);
        kit.text(@src(), "lugar, materiales, ropa, objetos", 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    }
    if (!shows_bible) return;
    kit.gap(@src(), 1, 14);
    if (editing_bible) {
        var te = kit.textArea(@src(), &bible_draft, "", 13, 220, .{ .color_fill = T.field, .corner_radius = Rect.all(8), .padding = Rect.all(6) });
        te.deinit();
        kit.gap(@src(), 1, 8);
        var row = kit.hstack(@src(), .{});
        defer row.deinit();
        if (kit.button(@src(), .compact, "Cancelar", .{}, .{})) editing_bible = false;
        kit.gap(@src(), 8, 1);
        if (kit.button(@src(), .compact, "Guardar", .{}, .{})) {
            s.soundBible = app.state.alloc().dupe(u8, std.mem.trim(u8, bible_draft.items, " \t\r\n")) catch s.soundBible;
            editing_bible = false;
            app.state.changed();
        }
    } else {
        kit.paragraph(@src(), s.soundBible, 13, .regular, T.text_primary, .{});
        kit.gap(@src(), 1, 8);
        if (kit.button(@src(), .compact, "Editar biblia", .{ .icon = "pencil" }, .{})) {
            setList(&bible_draft, s.soundBible);
            editing_bible = true;
        }
    }
}

// MARK: - Bloque

fn blockSection(ctx: *Ctx, b: script.Block, index: usize, scroll_to: ?[]const u8) void {
    const s = ctx.s;
    const a = kit.frameAlloc();
    const cues = studio.cuesInBlock(s, b, a);
    var ready: usize = 0;
    for (cues) |c| {
        const seg = c.segment(a) catch continue;
        if (studio.status(s, seg, a) == .ready) ready += 1;
    }
    const pending = cues.len - ready;
    const working = layer.currentBlock() == b.index;
    const is_open = expanded.contains(b.index);

    var v = kit.vstack(@src(), .{ .id_extra = index, .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(12), .padding = Rect.all(14), .border = Rect.all(if (working) 2 else 0), .color_border = T.layer });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        {
            var t = kit.pressable(@src(), .{ .gravity_y = 0.5 });
            defer t.deinit();
            if (t.clicked()) {
                if (is_open) _ = expanded.remove(b.index) else expanded.put(fa(), b.index, {}) catch {};
            }
            var h = kit.hstack(@src(), .{});
            defer h.deinit();
            kit.icon(@src(), if (is_open) "chevron-down" else "chevron-right", 11, T.text_muted, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 10, 1);
            var n = kit.hstack(@src(), .{ .background = true, .color_fill = T.ink, .corner_radius = Rect.all(8), .min_size_content = .{ .w = 26, .h = 26 }, .max_size_content = .size(.{ .w = 26, .h = 26 }), .gravity_y = 0.5 });
            kit.text(@src(), kit.fmt("{d}", .{b.index}), 12, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
            n.deinit();
            kit.gap(@src(), 10, 1);
            kit.text(@src(), if (b.title.len == 0) kit.fmt("Bloque {d}", .{b.index}) else b.title, 15, .bold, T.text_primary, .{ .gravity_y = 0.5 });
        }
        if (working) {
            kit.gap(@src(), 10, 1);
            studio_view.spinner(14);
        }
        if (cues.len > 0) {
            kit.gap(@src(), 10, 1);
            kit.progressBar(@src(), @floatFromInt(ready), @floatFromInt(@max(cues.len, 1)), T.layer, 6, .{ .expand = .none, .min_size_content = .{ .w = 70, .h = 6 }, .gravity_y = 0.5 });
            kit.gap(@src(), 10, 1);
            kit.text(@src(), kit.fmt("{d}/{d}", .{ ready, cues.len }), 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        }
        kit.spacer(@src());
        kit.gap(@src(), 8, 1);
        if (pending > 0) {
            if (kit.button(@src(), .compact, kit.fmt("Generar ({d})", .{pending}), .{ .icon = "volume-2", .enabled = studio.st.batch == null }, .{ .gravity_y = 0.5 })) {
                var ids: std.ArrayList([]const u8) = .empty;
                for (cues) |c| ids.append(a, c.id) catch {};
                studio.generatePendingLayer(ids.items);
            }
            kit.gap(@src(), 10, 1);
        }
        if (kit.button(@src(), .compact, if (cues.len == 0) "Dirigir bloque" else "Rehacer bloque", .{ .icon = "wand-sparkles", .enabled = !layer.isCreating() }, .{ .gravity_y = 0.5 })) {
            layer.create(&.{b.index});
        }
    }
    if (!is_open) return;
    kit.gap(@src(), 1, 12);
    if (cues.len == 0) {
        kit.text(@src(), "Sin sonidos todavía.", 13, .regular, T.text_muted, .{});
        return;
    }
    var first = true;
    for (b.segments, 0..) |seg, si| {
        if (seg.kind == .effect) continue;
        var own: std.ArrayList(LayerCue) = .empty;
        var all: std.ArrayList(LayerCue) = .empty;
        for (cues) |c| if (std.mem.eql(u8, c.anchorId, seg.id)) {
            all.append(a, c) catch {};
            if (matches(s, c)) own.append(a, c) catch {};
        };
        std.mem.sort(LayerCue, own.items, ctx, struct {
            fn lt(c: *Ctx, x: LayerCue, y: LayerCue) bool {
                const sx = if (c.placed.get(x.id)) |p| p.start else 0;
                const sy = if (c.placed.get(y.id)) |p| p.start else 0;
                return sx < sy;
            }
        }.lt);
        if (seg.kind == .pause and own.items.len == 0 and !studio.isEnabled(seg)) continue;
        if (!first) kit.gap(@src(), 1, 12);
        first = false;
        var g = kit.vstack(@src(), .{ .id_extra = si, .expand = .horizontal, .background = true, .color_fill = T.content, .corner_radius = Rect.all(10), .padding = Rect.all(12) });
        defer g.deinit();
        if (seg.kind == .narration) {
            voiceText(ctx, seg, all.items);
        } else {
            pauseHeader(s, seg);
        }
        for (own.items, 0..) |cue, ci| {
            kit.gap(@src(), 1, 6);
            var holder = kit.vstack(@src(), .{ .id_extra = ci, .expand = .horizontal });
            defer holder.deinit();
            cueRow(ctx, cue, ctx.placed.get(cue.id), ctx.anchors.get(seg.id));
            if (scroll_to) |id| if (std.mem.eql(u8, id, cue.id)) dvui.scrollTo(.{ .screen_rect = holder.data().borderRectScale().r });
        }
    }
}

/// Texto de la frase; las palabras con efectos, en color y con su número de efectos.
fn voiceText(ctx: *Ctx, seg: script.Segment, all: []const LayerCue) void {
    const a = kit.frameAlloc();
    var tl = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .background = false, .padding = .{ .h = 2 }, .margin = .{}, .expand = .horizontal });
    defer tl.deinit();
    const body = T.fontSpaced(13, .regular, 3);
    const anchor = ctx.anchors.get(seg.id) orelse {
        tl.addText(seg.text, .{ .font = body, .color_text = T.text_muted });
        return;
    };
    var bold = T.fontSpaced(13, .bold, 3);
    bold.line_height_factor = body.line_height_factor;
    const words = studio.wordsOf(anchor, a);
    var counts: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    var ambience: std.AutoHashMapUnmanaged(i64, void) = .empty;
    for (all) |c| {
        if (c.isAmbient()) {
            if (c.wordIndex) |w| ambience.put(a, w, {}) catch {};
        } else {
            const e = counts.getOrPut(a, c.wordIndex orelse 0) catch continue;
            if (!e.found_existing) e.value_ptr.* = 0;
            e.value_ptr.* += 1;
        }
    }
    for (words, 0..) |w, i| {
        const idx: i64 = @intCast(i);
        if (ambience.contains(idx)) tl.addText("↺", .{ .font = body, .color_text = T.layer });
        if (counts.get(idx)) |n| {
            tl.addText(w.text, .{ .font = bold, .color_text = T.layer });
            if (n > 1) tl.addText(superscript(a, n), .{ .font = body, .color_text = T.layer });
        } else tl.addText(w.text, .{ .font = body, .color_text = T.text_primary });
        tl.addText(" ", .{ .font = body, .color_text = T.text_primary });
    }
}

/// "⁽3⁾": el número de efectos en superíndice.
fn superscript(a: std.mem.Allocator, n: usize) []const u8 {
    const digits = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return "";
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "⁽") catch {};
    for (s) |ch| out.appendSlice(a, digits[ch - '0']) catch {};
    out.appendSlice(a, "⁾") catch {};
    return out.items;
}

fn pauseHeader(s: *model.Story, pause: script.Segment) void {
    const q = pause.isQuestionPause();
    const color = if (q) T.question else T.pause;
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.iconTile(@src(), if (q) "questionmark" else "pause-fill", color, 22, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 8, 1);
    var sb: [16]u8 = undefined;
    kit.text(@src(), kit.fmt("{s} · {s}", .{ if (q) "Pregunta" else "Pausa", text.formatSeconds(&sb, pause.pauseDuration orelse 3) }), 12, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
    if (studio.wordBefore(s, pause, kit.frameAlloc())) |word| {
        kit.gap(@src(), 8, 1);
        kit.text(@src(), kit.fmt("tras «{s}»", .{word}), 11, .medium, color, .{ .gravity_y = 0.5 });
    }
    kit.gap(@src(), 8, 1);
    dvui.labelNoFmt(@src(), pause.text, .{}, .{ .font = T.italic(12), .color_text = T.text_muted, .gravity_y = 0.5, .padding = .{}, .margin = .{} });
    if (!studio.isEnabled(pause)) {
        kit.gap(@src(), 8, 1);
        kit.text(@src(), "desactivada", 11, .regular, T.layer, .{ .gravity_y = 0.5 });
    }
}

// MARK: - Efecto

fn isEditing(id: []const u8) bool {
    return std.mem.eql(u8, edit_id.items, id);
}

fn wordText(anchor: ?Clip, cue: LayerCue) ?[]const u8 {
    const an = anchor orelse return null;
    const i = cue.wordIndex orelse return null;
    const words = studio.wordsOf(an, kit.frameAlloc());
    return if (i >= 0 and i < words.len) words[@intCast(i)].text else null;
}

/// Un efecto de la capa, compacto: escuchar, momento, nombre, estado, volumen y acciones; se despliega para editar.
fn cueRow(ctx: *Ctx, cue: LayerCue, clip: ?Clip, anchor: ?Clip) void {
    const s = ctx.s;
    const a = kit.frameAlloc();
    const seg = cue.segment(a) catch return;
    const status = studio.status(s, seg, a);
    const take = s.activeTake(cue.id);
    const selected = studio.isSelected(cue.id);
    const editing = isEditing(cue.id);
    const previewing = studio.isPreviewing(cue.id);

    var card = kit.pressable(@src(), .{ .expand = .horizontal, .background = true, .color_fill = if (selected) T.alpha(T.layer, 0.10) else T.surface, .color_fill_hover = if (selected) T.alpha(T.layer, 0.10) else T.surface, .color_fill_press = if (selected) T.alpha(T.layer, 0.10) else T.surface, .corner_radius = Rect.all(12), .border = Rect.all(if (selected) 1.5 else 0), .color_border = T.layer, .padding = .{ .x = 8, .y = 5, .w = 8, .h = 5 } });
    defer card.deinit();
    if (card.clicked()) studio.select(cue.id);
    dvui.cursorSet(.arrow);
    kit.tooltip(@src(), card.data(), cue.prompt);
    var v = kit.vstack(@src(), .{ .expand = .horizontal });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        if (kit.button(@src(), .compact, "", .{ .icon = if (previewing) "square-fill" else "play-fill", .enabled = take != null }, .{ .gravity_y = 0.5 })) studio.previewEffect(cue.id);
        kit.gap(@src(), 8, 1);
        var tb: [16]u8 = undefined;
        kit.text(@src(), if (clip) |c| text.formatTime(&tb, c.start) else "—", 11, .medium, T.text_muted, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 40, .h = 1 } });
        kit.gap(@src(), 8, 1);
        if (cue.isAmbient()) {
            kit.icon(@src(), "repeat", 11, T.layer, .{ .gravity_y = 0.5 });
            kit.gap(@src(), 8, 1);
        }
        kit.text(@src(), cue.label, 13, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
        if (wordText(anchor, cue)) |w| {
            kit.gap(@src(), 8, 1);
            var ob: [24]u8 = undefined;
            kit.text(@src(), kit.fmt("«{s}»{s}", .{ w, offsetText(&ob, cue.offset) }), 11, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        }
        kit.gap(@src(), 8, 1);
        studio_view.statusChip(status, if (take) |t| t.duration else null, "Prompt cambiado");
        kit.gap(@src(), 8, 1);
        volumeBar(cue.volume);
        kit.spacer(@src());
        kit.gap(@src(), 6, 1);
        if (!editing) actions(s, cue, seg, status, take != null);
    }
    if (editing) editor(cue, anchor);
    if (studio.errorFor(cue.id)) |e| {
        kit.gap(@src(), 1, 6);
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.icon(@src(), "triangle-alert-fill", 12, T.danger, .{});
        kit.gap(@src(), 6, 1);
        kit.paragraph(@src(), e, 12, .regular, T.danger, .{});
    }
}

fn offsetText(buf: []u8, offset: f64) []const u8 {
    if (@abs(offset) < 0.05) return "";
    var sb: [16]u8 = undefined;
    const secs = text.formatSeconds(&sb, @round(offset * 10) / 10);
    return std.fmt.bufPrint(buf, " {s}{s}", .{ if (offset > 0) "+" else "", secs }) catch "";
}

/// Barrita de volumen (0…1).
fn volumeBar(value: f64) void {
    var b = kit.hstack(@src(), .{ .min_size_content = .{ .w = 34, .h = 5 }, .max_size_content = .size(.{ .w = 34, .h = 5 }), .gravity_y = 0.5 });
    defer b.deinit();
    const rs = b.data().contentRectScale();
    rs.r.fill(.all(2.5 * rs.s), .{ .color = T.button, .fade = 1 });
    var done = rs.r;
    done.w = rs.r.w * @as(f32, @floatCast(std.math.clamp(value, 0, 1)));
    done.fill(.all(2.5 * rs.s), .{ .color = T.alpha(T.layer, 0.7), .fade = 1 });
    kit.tooltip(@src(), b.data(), kit.fmt("Volumen {d}%", .{@as(i64, @intFromFloat(@round(value * 100)))}));
}

fn actions(s: *model.Story, cue: LayerCue, seg: script.Segment, status: studio.Status, has_take: bool) void {
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    if (kit.button(@src(), .compact, "", .{ .icon = if (has_take) "rotate-cw" else "volume-2", .enabled = status != .generating and cue.prompt.len > 0 }, .{ .gravity_y = 0.5 })) studio.generate(seg);
    const versions = s.takesFor(kit.frameAlloc(), cue.id) catch &.{};
    if (versions.len > 1) {
        kit.gap(@src(), 4, 1);
        studio_view.versionsMenu(s, cue.id);
    }
    kit.gap(@src(), 4, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "circle-play" }, .{ .gravity_y = 0.5 })) studio.playSegment(cue.id);
    kit.gap(@src(), 4, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "pencil" }, .{ .gravity_y = 0.5 })) {
        draft = cue;
        setList(&draft_label, cue.label);
        setList(&draft_prompt, cue.prompt);
        setList(&edit_id, cue.id);
    }
    kit.gap(@src(), 4, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "trash-2" }, .{ .gravity_y = 0.5 })) setList(&confirm_remove, cue.id);
}

fn editor(cue: LayerCue, anchor: ?Clip) void {
    _ = cue;
    const a = kit.frameAlloc();
    const words = if (anchor) |an| studio.wordsOf(an, a) else &.{};
    kit.gap(@src(), 1, 10);
    {
        var te = kit.textField(@src(), &draft_label, "Qué es (en español)", 13, .{ .min_size_content = .{ .w = 360, .h = 1 }, .max_size_content = .width(360), .color_fill = T.field, .border = Rect.all(1), .color_border = T.field_border, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .y = 6, .w = 10, .h = 6 } });
        te.deinit();
    }
    kit.gap(@src(), 1, 8);
    kit.text(@src(), "Prompt para ElevenLabs (en inglés suena mejor)", 11, .semibold, T.text_muted, .{});
    kit.gap(@src(), 1, 8);
    {
        var te = kit.textArea(@src(), &draft_prompt, "", 13, 70, .{ .color_fill = T.field, .border = Rect.all(1), .color_border = T.field_border, .corner_radius = Rect.all(8), .padding = Rect.all(6) });
        te.deinit();
    }
    kit.gap(@src(), 1, 8);
    {
        var row = kit.hstack(@src(), .{});
        defer row.deinit();
        if (draft.wordIndex != null and words.len > 0) {
            const idx: usize = @intCast(std.math.clamp(draft.wordIndex.?, 0, @as(i64, @intCast(words.len)) - 1));
            var wv: f64 = @floatFromInt(idx);
            if (kit.stepper(@src(), kit.fmt("Palabra: «{s}»", .{words[idx].text}), &wv, 0, @floatFromInt(words.len - 1), 1, .{})) draft.wordIndex = @intFromFloat(@round(wv));
            kit.gap(@src(), 16, 1);
        }
        const sign: []const u8 = if (draft.offset >= 0) "+" else "";
        _ = kit.stepper(@src(), kit.fmt("Desfase {s}{d:.1} s", .{ sign, draft.offset }), &draft.offset, -0.5, 30, 0.1, .{});
        kit.gap(@src(), 16, 1);
        var amb = draft.isAmbient();
        if (kit.toggleSwitch(@src(), "Ambiente en bucle", &amb, T.layer, .{})) draft.ambient = if (amb) true else null;
    }
    kit.gap(@src(), 1, 8);
    {
        var row = kit.hstack(@src(), .{});
        defer row.deinit();
        if (!draft.isAmbient()) {
            var d = draft.duration orelse script.EffectMarker.estimated_duration;
            var sb: [16]u8 = undefined;
            if (kit.stepper(@src(), kit.fmt("Duración {s}", .{text.formatSeconds(&sb, d)}), &d, script.EffectMarker.min, script.EffectMarker.max, 0.5, .{})) draft.duration = d;
            kit.gap(@src(), 16, 1);
        }
        kit.text(@src(), "Volumen", 12, .regular, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 6, 1);
        _ = kit.slider(@src(), &draft.volume, LayerCue.volume_min, LayerCue.volume_max, 140, T.layer, .{});
        kit.gap(@src(), 6, 1);
        kit.text(@src(), kit.fmt("{d}%", .{@as(i64, @intFromFloat(@round(draft.volume * 100)))}), 12, .regular, T.text_primary, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 36, .h = 1 } });
    }
    kit.gap(@src(), 1, 8);
    var row = kit.hstack(@src(), .{});
    defer row.deinit();
    if (kit.button(@src(), .compact, "Cancelar", .{}, .{})) edit_id.clearRetainingCapacity();
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "Guardar", .{}, .{})) save(false);
    kit.gap(@src(), 8, 1);
    const empty = std.mem.trim(u8, draft_prompt.items, " \t\r\n").len == 0;
    if (kit.button(@src(), .compact, "Guardar y generar", .{ .icon = "volume-2", .enabled = !empty }, .{})) save(true);
}

fn save(generate: bool) void {
    const a = app.state.alloc();
    var updated = draft;
    updated.prompt = a.dupe(u8, std.mem.trim(u8, draft_prompt.items, " \t\r\n")) catch return;
    updated.label = a.dupe(u8, std.mem.trim(u8, draft_label.items, " \t\r\n")) catch return;
    if (updated.isAmbient()) updated.duration = script.EffectMarker.max;
    studio.updateCue(updated);
    edit_id.clearRetainingCapacity();
    if (generate) {
        const seg = updated.segment(a) catch return;
        studio.generate(seg);
    }
}

fn removeConfirmation() void {
    if (confirm_remove.items.len == 0) return;
    switch (modals.confirm(@src(), "¿Quitar este sonido de la capa?", "", "Quitar")) {
        .none => {},
        .cancel => confirm_remove.clearRetainingCapacity(),
        .confirm => {
            studio.removeCue(confirm_remove.items);
            confirm_remove.clearRetainingCapacity();
        },
    }
}
