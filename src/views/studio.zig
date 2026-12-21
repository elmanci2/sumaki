//! Pasos Voz y Sonido: editor arriba y línea de tiempo abajo. AudioStudioView.swift,
//! SegmentEditorRow.swift, PauseEditorRow.swift y EffectEditorRow.swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const menu = @import("../ui/menu.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const text = @import("../core/text.zig");
const studio = @import("../studio/studio.zig");
const timeline = @import("timeline.zig");
const story_view = @import("story.zig");
const sound_view = @import("sound.zig");
const modals = @import("modals.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;
const Clip = studio.Clip;

/// Fila en edición (una a la vez) y sus borradores.
var editing: std.ArrayList(u8) = .empty;
var draft: std.ArrayList(u8) = .empty;
var pause_duration: f64 = 3;
var pause_question = false;
var effect_auto = true;
var effect_duration: f64 = script.EffectMarker.estimated_duration;
var confirm_remove: std.ArrayList(u8) = .empty;

fn isEditing(id: []const u8) bool {
    return std.mem.eql(u8, editing.items, id);
}

fn setEditing(id: []const u8) void {
    editing.clearRetainingCapacity();
    editing.appendSlice(kit.fieldAllocator(), id) catch {};
}

fn setDraft(str: []const u8) void {
    draft.clearRetainingCapacity();
    draft.appendSlice(kit.fieldAllocator(), str) catch {};
}

pub fn view(p: *model.Project, s: *model.Story, step: app.Step) void {
    _ = p;
    studio.bind(s, if (step == .voice) .voice else .sound);
    studio.tick();
    if (studio.st.batch != null or studio.st.generating.items.len > 0) dvui.refresh(null, @src(), null);
    const a = kit.frameAlloc();
    const l = studio.layout(s, a);

    const avail = dvui.parentGet().data().contentRect().h;
    toolbar(s);
    {
        const h = @max(80, avail - 61 - timeline.height(s, l));
        var body = kit.vstack(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 10, .h = h }, .max_size_content = .height(h) });
        defer body.deinit();
        switch (studio.st.mode) {
            .voice => voiceEditor(s, l),
            .sound => sound_view.view(s, l),
        }
    }
    timeline.view(s, l);
    removeConfirmation();
}

// MARK: - Barra superior

fn toolbar(s: *model.Story) void {
    const a = kit.frameAlloc();
    const c = studio.counts(s, a);
    const dc = s.doc().counts();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 60 }, .max_size_content = .height(60) });
        defer row.deinit();
        if (studio.st.mode == .voice) {
            kit.statValue(@src(), "Voz", kit.fmt("{d}/{d}", .{ c.voice_ready, c.voice_total }), 15, .{ .gravity_y = 0.5 });
        } else {
            kit.statValue(@src(), "Sonidos", kit.fmt("{d}/{d}", .{ c.layer_ready, s.soundLayer.len }), 15, .{ .gravity_y = 0.5 });
        }
        kit.gap(@src(), 16, 1);
        kit.statValue(@src(), "Pausas", kit.fmt("{d} · {d}?", .{ dc.pauses, dc.questions }), 15, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        kit.gap(@src(), 12, 1);

        const avail = row.data().contentRect().w;
        toggles(c, avail == 0 or avail > 900);
        if (studio.st.mode == .voice) voiceActions(c);
    }
    kit.divider(@src(), .{});
}

fn toggles(c: studio.Counts, labels: bool) void {
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    if (kit.pillChip(@src(), if (labels) "Capa" else "", "layers-fill", T.layer, studio.showsLayer(), .{ .id_extra = 0 })) studio.setShowsLayer(!studio.showsLayer());
    if (c.effects_total > 0) {
        kit.gap(@src(), 6, 1);
        if (kit.pillChip(@src(), if (labels) "@SONIDO" else "", "volume-2-fill", T.effect, studio.showsEffects(), .{ .id_extra = 1 })) studio.setShowsEffects(!studio.showsEffects());
    }
    kit.gap(@src(), 6, 1);
    if (kit.pillChip(@src(), if (labels) "Pausas" else "", "pause-fill", T.pause, studio.showsPauses(), .{ .id_extra = 2 })) studio.setShowsPauses(!studio.showsPauses());
    kit.gap(@src(), 6, 1);
    if (kit.pillChip(@src(), if (labels) "Preguntas" else "", "questionmark", T.question, studio.showsQuestionPauses(), .{ .id_extra = 3 })) studio.setShowsQuestionPauses(!studio.showsQuestionPauses());
    kit.gap(@src(), 10, 1);
}

/// Progreso del lote con pausar y detener (BatchControls).
pub fn batchControls(color: dvui.Color) void {
    const b = studio.st.batch orelse return;
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    kit.progressBar(@src(), @floatFromInt(b.done), @floatFromInt(@max(b.total, 1)), color, 6, .{ .expand = .none, .min_size_content = .{ .w = 100, .h = 6 }, .gravity_y = 0.5 });
    kit.gap(@src(), 8, 1);
    kit.text(@src(), if (studio.st.is_pausing) "Pausando…" else kit.fmt("{d} / {d}", .{ b.done, b.total }), 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "Pausar", .{ .icon = "pause-fill", .enabled = !studio.st.is_pausing }, .{ .gravity_y = 0.5 })) studio.pauseBatch();
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "square-fill" }, .{ .gravity_y = 0.5 })) studio.cancelBatch();
}

fn voiceActions(c: studio.Counts) void {
    if (studio.st.batch != null) return batchControls(T.voice);
    if (c.pending_effects > 0 and studio.showsEffects()) {
        if (kit.button(@src(), .compact, kit.fmt("@SONIDO ({d})", .{c.pending_effects}), .{ .icon = "volume-2" }, .{ .gravity_y = 0.5 })) studio.generatePending(.effects);
        kit.gap(@src(), 10, 1);
    }
    if (c.pending_voice == 0) {
        if (kit.button(@src(), .primary, "Siguiente: Sonido", .{ .icon = "arrow-right" }, .{ .gravity_y = 0.5 })) app.state.setStep(.sound);
    } else {
        const paused = studio.st.paused_batch == .voice;
        if (kit.button(@src(), .primary, kit.fmt("{s} ({d})", .{ if (paused) "Reanudar voz" else "Generar voz", c.pending_voice }), .{ .icon = if (paused) "play-fill" else "audio-lines", .tint = T.voice }, .{ .gravity_y = 0.5 })) studio.generatePending(.voice);
    }
}

// MARK: - Modo Voz

var voice_scroll: dvui.ScrollInfo = .{};
var last_selected: [64]u8 = undefined;
var last_selected_len: usize = 0;

fn voiceEditor(s: *model.Story, l: studio.Layout) void {
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &voice_scroll }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var col = kit.column(@src(), 860, Rect.all(24), .{});
    defer col.deinit();
    // Al elegir otro segmento (p. ej. en la línea de tiempo), se centra su fila.
    const sel = studio.st.selected orelse "";
    const changed = !(sel.len == last_selected_len and std.mem.eql(u8, last_selected[0..last_selected_len], sel[0..@min(sel.len, last_selected.len)]));
    if (changed) {
        const n = @min(sel.len, last_selected.len);
        @memcpy(last_selected[0..n], sel[0..n]);
        last_selected_len = n;
        // Un efecto de la capa elegido en la línea de tiempo se edita en el paso Sonido.
        if (s.findCue(sel) != null) app.state.setStep(.sound);
    }
    for (s.doc().blocks, 0..) |b, i| {
        if (i > 0) kit.gap(@src(), 1, 22);
        blockSection(s, l, b, i, if (changed) sel else null);
    }
}

fn blockSection(s: *model.Story, l: studio.Layout, b: script.Block, index: usize, scroll_to: ?[]const u8) void {
    var v = kit.vstack(@src(), .{ .id_extra = index, .expand = .horizontal });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        var n = kit.hstack(@src(), .{ .background = true, .color_fill = T.ink, .corner_radius = Rect.all(8), .min_size_content = .{ .w = 26, .h = 26 }, .max_size_content = .size(.{ .w = 26, .h = 26 }), .gravity_y = 0.5 });
        kit.text(@src(), kit.fmt("{d}", .{b.index}), 12, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        n.deinit();
        kit.gap(@src(), 10, 1);
        kit.text(@src(), if (b.title.len == 0) kit.fmt("Bloque {d}", .{b.index}) else b.title, 16, .bold, T.text_primary, .{ .gravity_y = 0.5 });
        if (b.summary.len > 0) {
            kit.gap(@src(), 10, 1);
            infoTip(b.summary, 13);
        }
    }
    for (b.segments, 0..) |seg, i| {
        const visible = switch (seg.kind) {
            .effect => studio.showsEffects(),
            .pause => studio.isEnabled(seg),
            .narration => true,
        };
        if (!visible) continue;
        kit.gap(@src(), 1, 10);
        var holder = kit.vstack(@src(), .{ .id_extra = i, .expand = .horizontal });
        defer holder.deinit();
        switch (seg.kind) {
            .pause => pauseRow(s, l, seg),
            .effect => effectRow(s, seg),
            .narration => segmentRow(s, l, b, seg),
        }
        if (scroll_to) |id| if (std.mem.eql(u8, id, seg.id)) {
            const r = holder.data().rectScale().r;
            _ = r;
            dvui.scrollTo(.{ .screen_rect = holder.data().borderRectScale().r });
        };
    }
}

/// Icono ⓘ con el texto al pasar el ratón (InfoTip).
pub fn infoTip(str: []const u8, size: f32) void {
    var b = kit.pressable(@src(), .{ .gravity_y = 0.5 });
    defer b.deinit();
    kit.icon(@src(), "info", size, if (b.hovered()) T.accent else T.text_muted, .{});
    kit.tooltip(@src(), b.data(), str);
}

/// Etiqueta de estado de un segmento (StatusChip).
pub fn statusChip(status: studio.Status, duration: ?f64, outdated_title: []const u8) void {
    const color = switch (status) {
        .missing => T.danger,
        .outdated => T.warning,
        .generating => T.accent,
        .ready => T.create,
        .pause => T.pause,
    };
    var tb: [16]u8 = undefined;
    const title = switch (status) {
        .missing => "Falta",
        .outdated => outdated_title,
        .generating => "Generando",
        .pause => "Pausa",
        .ready => if (duration) |d| kit.fmt("Listo · {s}", .{text.formatTime(&tb, d)}) else "Listo",
    };
    var b = kit.hstack(@src(), .{ .background = true, .color_fill = T.alpha(color, 0.12), .corner_radius = Rect.all(8), .padding = .{ .x = 8, .y = 3, .w = 8, .h = 3 }, .gravity_y = 0.5 });
    defer b.deinit();
    kit.text(@src(), title, 11, .semibold, color, .{});
}

fn errorLabel(id: []const u8) void {
    const e = studio.errorFor(id) orelse return;
    kit.gap(@src(), 1, 10);
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.icon(@src(), "triangle-alert-fill", 13, T.danger, .{});
    kit.gap(@src(), 6, 1);
    kit.paragraph(@src(), e, 13, .regular, T.danger, .{});
}

fn generatingLabel() void {
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5, .padding = .{ .x = 6, .w = 6 } });
    defer row.deinit();
    spinner(14);
    kit.gap(@src(), 6, 1);
    kit.text(@src(), "Generando…", 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
}

/// Indicador de actividad que gira.
pub fn spinner(size: f32) void {
    spinnerColor(size, T.text_muted);
}

/// `spinner` en otro color (p. ej. blanco sobre un botón).
pub fn spinnerColor(size: f32, color: dvui.Color) void {
    var b = kit.hstack(@src(), .{ .min_size_content = .{ .w = size, .h = size }, .gravity_y = 0.5 });
    const rs = b.data().contentRectScale();
    b.deinit();
    const t: f32 = @floatCast(@as(f64, @floatFromInt(@mod(std.time.milliTimestamp(), 1000))) / 1000.0);
    const cx = rs.r.x + rs.r.w / 2;
    const cy = rs.r.y + rs.r.h / 2;
    const rad = rs.r.w / 2 - 1.5 * rs.s;
    var pts: [16]dvui.Point.Physical = undefined;
    for (&pts, 0..) |*pt, i| {
        const ang = (t + @as(f32, @floatFromInt(i)) / 16 * 0.75) * std.math.tau;
        pt.* = .{ .x = cx + @cos(ang) * rad, .y = cy + @sin(ang) * rad };
    }
    dvui.Path.stroke(.{ .points = &pts }, .{ .thickness = 2 * rs.s, .color = color });
    dvui.refresh(null, @src(), null);
}

/// Menú de versiones de un segmento o efecto: activar o eliminar (TakeVersionsMenu).
pub fn versionsMenu(s: *model.Story, id: []const u8) void {
    const a = kit.frameAlloc();
    const vs = s.takesFor(a, id) catch return;
    if (vs.len == 0) return;
    const active = s.activeTake(id);
    var number: usize = 1;
    for (vs, 0..) |t, i| if (t == active) {
        number = i + 1;
    };
    var t = menu.trigger(@src(), .{ .background = true, .color_fill = T.button, .color_fill_hover = T.hover, .color_fill_press = T.selected, .corner_radius = Rect.all(9), .padding = .{ .x = 12, .w = 12 }, .min_size_content = .{ .w = 10, .h = 30 }, .gravity_y = 0.5 });
    defer t.deinit();
    {
        var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer row.deinit();
        kit.icon(@src(), "history", 13, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 7, 1);
        kit.text(@src(), kit.fmt("v{d} de {d}", .{ number, vs.len }), 13, .medium, T.text_primary, .{ .gravity_y = 0.5 });
    }
    kit.tooltip(@src(), t.data(), "Versiones generadas");
    const from = t.finish() orelse return;
    var fm = menu.open(@src(), from);
    defer fm.deinit();
    var i = vs.len;
    while (i > 0) {
        i -= 1;
        const take = vs[i];
        var cb: [16]u8 = undefined;
        var db: [16]u8 = undefined;
        const title = kit.fmt("v{d} · {s} · {s}", .{ i + 1, text.clockTime(&cb, take.createdAt), text.formatTime(&db, take.duration) });
        if (menu.item(@src(), title, .{ .checked = take == active, .id = i }) != null) {
            studio.activate(take);
            fm.close();
        }
    }
    if (active) |act| {
        menu.separator(@src());
        if (menu.item(@src(), "Eliminar versión actual", .{ .icon = "trash-2", .color = T.danger, .id = 9999 }) != null) {
            studio.deleteTake(act);
            fm.close();
        }
    }
}

// MARK: - Fila de voz

fn segmentRow(s: *model.Story, l: studio.Layout, b: script.Block, seg: script.Segment) void {
    const a = kit.frameAlloc();
    const status = studio.status(s, seg, a);
    const active = s.activeTake(seg.id);
    const playing = studio.isPlayingSegment(l, seg.id);
    const selected = studio.isSelected(seg.id);
    const edit = isEditing(seg.id);

    var card = kit.pressable(@src(), .{ .expand = .horizontal, .background = true, .color_fill = if (playing or selected) T.active_fill else T.surface, .color_fill_hover = if (playing or selected) T.active_fill else T.surface, .color_fill_press = if (playing or selected) T.active_fill else T.surface, .corner_radius = Rect.all(T.card_radius), .padding = Rect.all(16) });
    defer card.deinit();
    if (card.clicked()) studio.select(seg.id);
    dvui.cursorSet(.arrow);
    var v = kit.vstack(@src(), .{ .expand = .horizontal });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.text(@src(), kit.fmt("{d}.{d}", .{ b.index, seg.index }), 12, .bold, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        statusChip(status, if (active) |t| t.duration else null, "Texto cambiado");
        kit.gap(@src(), 8, 1);
        var nb: [16]u8 = undefined;
        kit.text(@src(), kit.fmt("{s} car.", .{text.thousands(&nb, text.charCount(seg.text))}), 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        kit.gap(@src(), 8, 1);
        if (active != null) {
            if (kit.button(@src(), .compact, if (playing) "Pausar" else "Escuchar", .{ .icon = if (playing) "pause-fill" else "play-fill", .enabled = status != .generating }, .{ .gravity_y = 0.5 })) {
                if (playing) studio.st.player.pause() else studio.playSegment(seg.id);
            }
            kit.gap(@src(), 8, 1);
            versionsMenu(s, seg.id);
            kit.gap(@src(), 8, 1);
        }
        {
            const clicked = kit.button(@src(), .compact, "", .{ .icon = "volume-2" }, .{ .gravity_y = 0.5 });
            if (clicked) studio.addEffect(seg.id, "", null);
        }
        kit.gap(@src(), 8, 1);
        if (kit.button(@src(), .compact, "Editar", .{ .icon = "pencil", .enabled = !edit and status != .generating }, .{ .gravity_y = 0.5 })) {
            setDraft(seg.text);
            setEditing(seg.id);
            studio.select(seg.id);
        }
        kit.gap(@src(), 8, 1);
        if (status == .generating) {
            generatingLabel();
        } else if (active == null) {
            if (kit.button(@src(), .primary, "Generar", .{ .icon = "audio-waveform", .tint = T.voice }, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = 28 }, .padding = .{ .x = 14, .w = 14 } })) studio.generate(seg);
        } else {
            if (kit.button(@src(), .compact, "Regenerar", .{ .icon = "rotate-cw" }, .{ .gravity_y = 0.5 })) studio.generate(seg);
        }
    }
    kit.gap(@src(), 1, 10);
    if (edit) {
        textEditor(seg, active != null);
    } else {
        story_view.highlighted(@src(), seg.text, 15, 4, .{});
    }
    errorLabel(seg.id);
}

fn textEditor(seg: script.Segment, has_take: bool) void {
    var te = kit.textArea(@src(), &draft, "", 15, 120, .{ .color_fill = T.content, .border = Rect.all(1), .color_border = T.accent, .corner_radius = Rect.all(8), .padding = Rect.all(8) });
    te.deinit();
    kit.gap(@src(), 1, 8);
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    var nb: [16]u8 = undefined;
    kit.text(@src(), kit.fmt("{s} caracteres", .{text.thousands(&nb, text.charCount(draft.items))}), 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    if (has_take) {
        kit.gap(@src(), 4, 1);
        kit.text(@src(), "· Al guardar, el audio quedará marcado para regenerar.", 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    }
    kit.spacer(@src());
    if (kit.button(@src(), .text, "Cancelar", .{}, .{ .gravity_y = 0.5 })) editing.clearRetainingCapacity();
    const trimmed = std.mem.trim(u8, draft.items, " \t\r\n");
    if (kit.button(@src(), .primary, "Guardar", .{ .enabled = trimmed.len > 0 }, .{ .gravity_y = 0.5 })) {
        if (!std.mem.eql(u8, trimmed, seg.text)) studio.updateText(seg.id, trimmed);
        editing.clearRetainingCapacity();
    }
}

// MARK: - Fila de pausa

fn pauseRow(s: *model.Story, l: studio.Layout, seg: script.Segment) void {
    const a = kit.frameAlloc();
    const selected = studio.isSelected(seg.id);
    const playing = studio.isPlayingSegment(l, seg.id);
    const q = seg.isQuestionPause();
    const color = if (q) T.question else T.pause;
    const edit = isEditing(seg.id);

    var card = kit.pressable(@src(), .{ .expand = .horizontal, .background = true, .color_fill = if (playing) T.alpha(color, 0.1) else T.content, .color_fill_hover = if (playing) T.alpha(color, 0.1) else T.content, .color_fill_press = if (playing) T.alpha(color, 0.1) else T.content, .corner_radius = Rect.all(8), .border = Rect.all(if (selected) 1.5 else 1), .color_border = if (selected) color else T.divider, .padding = .{ .x = 6, .y = 6, .w = 10, .h = 6 } });
    defer card.deinit();
    if (card.clicked()) studio.select(seg.id);
    dvui.cursorSet(.arrow);
    var row = kit.hstack(@src(), .{ .expand = .horizontal });
    defer row.deinit();
    kit.iconTile(@src(), if (q) "questionmark" else "pause-fill", color, 26, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 10, 1);
    if (edit) {
        if (kit.toggleSwitch(@src(), "Pregunta", &pause_question, T.question, .{})) {
            if (pause_question) pause_duration = @min(pause_duration, script.PauseMarker.question_maximum);
        }
        kit.gap(@src(), 10, 1);
        var sb: [16]u8 = undefined;
        _ = kit.stepper(@src(), text.formatSeconds(&sb, pause_duration), &pause_duration, script.PauseMarker.min, if (pause_question) script.PauseMarker.question_maximum else script.PauseMarker.max, 0.5, .{});
        kit.gap(@src(), 10, 1);
        var te = kit.textField(@src(), &draft, "Qué pasa durante la pausa (movimiento, efecto…)", 14, .{ .color_fill = T.content, .border = Rect.all(1), .color_border = color, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .y = 6, .w = 10, .h = 6 }, .gravity_y = 0.5 });
        const submitted = te.enter_pressed;
        te.deinit();
        kit.gap(@src(), 10, 1);
        if (kit.button(@src(), .text, "Cancelar", .{}, .{ .gravity_y = 0.5 })) editing.clearRetainingCapacity();
        kit.gap(@src(), 10, 1);
        if (kit.button(@src(), .compact, "Guardar", .{}, .{ .gravity_y = 0.5 }) or submitted) {
            studio.updatePause(seg.id, pause_duration, std.mem.trim(u8, draft.items, " \t\r\n"), pause_question);
            editing.clearRetainingCapacity();
        }
        return;
    }
    var sb: [16]u8 = undefined;
    kit.text(@src(), kit.fmt("{s} · {s}", .{ if (q) "Pregunta" else "Pausa", text.formatSeconds(&sb, seg.pauseDuration orelse 3) }), 13, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
    if (studio.wordBefore(s, seg, a)) |word| {
        kit.gap(@src(), 10, 1);
        var chip = kit.hstack(@src(), .{ .background = true, .color_fill = T.alpha(color, 0.1), .corner_radius = Rect.all(8), .padding = .{ .x = 6, .y = 2, .w = 6, .h = 2 }, .gravity_y = 0.5 });
        kit.text(@src(), kit.fmt("tras «{s}»", .{word}), 12, .medium, color, .{});
        kit.tooltip(@src(), chip.data(), "La voz se corta en esta palabra, suena el silencio y sigue");
        chip.deinit();
    }
    kit.gap(@src(), 10, 1);
    {
        dvui.labelNoFmt(@src(), if (seg.text.len == 0) "Silencio" else seg.text, .{}, .{ .font = T.italic(14), .color_text = T.text_muted, .gravity_y = 0.5, .expand = .horizontal, .padding = .{}, .margin = .{} });
    }
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = if (playing) "pause-fill" else "play-fill" }, .{ .gravity_y = 0.5 })) {
        if (playing) studio.st.player.pause() else studio.playSegment(seg.id);
    }
    kit.gap(@src(), 10, 1);
    if (kit.button(@src(), .compact, "Sonido", .{ .icon = "volume-2" }, .{ .gravity_y = 0.5 })) studio.addEffect(seg.id, seg.text, null);
    kit.gap(@src(), 10, 1);
    if (kit.button(@src(), .compact, "Editar", .{ .icon = "pencil" }, .{ .gravity_y = 0.5 })) {
        pause_duration = seg.pauseDuration orelse 3;
        pause_question = q;
        setDraft(seg.text);
        setEditing(seg.id);
        studio.select(seg.id);
    }
}

// MARK: - Fila de efecto (@SONIDO)

fn effectRow(s: *model.Story, seg: script.Segment) void {
    const a = kit.frameAlloc();
    const status = studio.status(s, seg, a);
    const active = s.activeTake(seg.id);
    const selected = studio.isSelected(seg.id);
    const previewing = studio.isPreviewing(seg.id);
    // Recién añadido: se abre editando.
    if (studio.st.editing_effect) |id| if (std.mem.eql(u8, id, seg.id)) {
        startEffectEdit(seg);
        studio.st.editing_effect = null;
    };
    const edit = isEditing(seg.id);

    var outer = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 24 } });
    defer outer.deinit();
    var card = kit.pressable(@src(), .{ .expand = .horizontal, .background = true, .color_fill = if (previewing) T.alpha(T.effect, 0.1) else T.content, .color_fill_hover = if (previewing) T.alpha(T.effect, 0.1) else T.content, .color_fill_press = if (previewing) T.alpha(T.effect, 0.1) else T.content, .corner_radius = Rect.all(12), .border = Rect.all(if (selected) 1.5 else 1), .color_border = if (selected) T.effect else T.divider, .padding = .{ .x = 14, .y = 10, .w = 14, .h = 10 } });
    defer card.deinit();
    if (card.clicked()) studio.select(seg.id);
    dvui.cursorSet(.arrow);
    var v = kit.vstack(@src(), .{ .expand = .horizontal });
    defer v.deinit();
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        kit.icon(@src(), "volume-2-fill", 14, T.effect, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        kit.text(@src(), "Sonido", 13, .semibold, T.effect, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        var db: [32]u8 = undefined;
        const dl = if (seg.effectDuration) |d| text.formatSeconds(&db, d) else if (studio.automaticDuration(s, seg, a)) |f| kit.fmt("Llena la pausa · {s}", .{text.formatSeconds(&db, f)}) else "Duración automática";
        kit.text(@src(), dl, 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        statusChip(status, if (active) |t| t.duration else null, "Prompt cambiado");
        kit.spacer(@src());
        if (!edit) effectActions(s, seg, status, active != null, previewing);
    }
    kit.gap(@src(), 1, 8);
    if (edit) {
        effectEditor(seg);
    } else {
        kit.paragraph(@src(), if (seg.text.len == 0) "Sin descripción" else seg.text, 14, .regular, if (seg.text.len == 0) T.text_muted else T.text_primary, .{});
    }
    errorLabel(seg.id);
}

fn effectActions(s: *model.Story, seg: script.Segment, status: studio.Status, has_take: bool, previewing: bool) void {
    if (has_take) {
        if (kit.button(@src(), .compact, "", .{ .icon = if (previewing) "square-fill" else "play-fill" }, .{ .gravity_y = 0.5 })) studio.previewEffect(seg.id);
        kit.gap(@src(), 8, 1);
        if (kit.button(@src(), .compact, "", .{ .icon = "square-play" }, .{ .gravity_y = 0.5 })) studio.playSegment(seg.id);
        kit.gap(@src(), 8, 1);
        versionsMenu(s, seg.id);
        kit.gap(@src(), 8, 1);
    }
    if (kit.button(@src(), .compact, "Editar", .{ .icon = "pencil", .enabled = status != .generating }, .{ .gravity_y = 0.5 })) startEffectEdit(seg);
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "trash-2", .enabled = status != .generating }, .{ .gravity_y = 0.5 })) {
        confirm_remove.clearRetainingCapacity();
        confirm_remove.appendSlice(kit.fieldAllocator(), seg.id) catch {};
    }
    kit.gap(@src(), 8, 1);
    if (status == .generating) {
        generatingLabel();
    } else if (!has_take) {
        if (kit.button(@src(), .primary, "Generar", .{ .icon = "audio-waveform", .enabled = seg.text.len > 0 }, .{ .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = 28 }, .padding = .{ .x = 14, .w = 14 } })) studio.generate(seg);
    } else {
        if (kit.button(@src(), .compact, "Regenerar", .{ .icon = "rotate-cw", .enabled = seg.text.len > 0 }, .{ .gravity_y = 0.5 })) studio.generate(seg);
    }
}

fn startEffectEdit(seg: script.Segment) void {
    setDraft(seg.text);
    effect_auto = seg.effectDuration == null;
    effect_duration = seg.effectDuration orelse script.EffectMarker.estimated_duration;
    setEditing(seg.id);
    studio.select(seg.id);
}

fn effectEditor(seg: script.Segment) void {
    var te = kit.textField(@src(), &draft, "Un solo sonido concreto, p. ej. «cuchara golpeando suavemente un plato»", 14, .{ .color_fill = T.content, .border = Rect.all(1), .color_border = T.effect, .corner_radius = Rect.all(8), .padding = .{ .x = 10, .y = 7, .w = 10, .h = 7 } });
    const submitted = te.enter_pressed;
    te.deinit();
    const trimmed = std.mem.trim(u8, draft.items, " \t\r\n");
    kit.gap(@src(), 1, 8);
    {
        var row = kit.hstack(@src(), .{ .expand = .horizontal });
        defer row.deinit();
        _ = kit.toggleSwitch(@src(), "Duración automática", &effect_auto, T.effect, .{});
        if (!effect_auto) {
            kit.gap(@src(), 12, 1);
            var sb: [16]u8 = undefined;
            _ = kit.stepper(@src(), text.formatSeconds(&sb, effect_duration), &effect_duration, script.EffectMarker.min, script.EffectMarker.max, 0.5, .{});
        }
        kit.spacer(@src());
        if (kit.button(@src(), .text, "Cancelar", .{}, .{ .gravity_y = 0.5 })) {
            editing.clearRetainingCapacity();
            // Un sonido recién añadido sin descripción no sirve de nada.
            if (seg.text.len == 0) studio.removeEffect(seg.id);
        }
        kit.gap(@src(), 12, 1);
        if ((kit.button(@src(), .compact, "Guardar", .{ .enabled = trimmed.len > 0 }, .{ .gravity_y = 0.5 }) or submitted) and trimmed.len > 0) {
            studio.updateEffect(seg.id, trimmed, if (effect_auto) null else effect_duration);
            editing.clearRetainingCapacity();
        }
    }
    kit.gap(@src(), 1, 8);
    kit.paragraph(@src(), "Describe la acción y cómo suena (objetos, materiales, distancia). Sin música ni voces. Antes de una pausa y sin duración fija, dura toda la pausa.", 12, .regular, T.text_muted, .{});
}

fn removeConfirmation() void {
    if (confirm_remove.items.len == 0) return;
    switch (modals.confirm(@src(), "¿Quitar este sonido?", "Se borrará del guion junto con sus versiones generadas.", "Quitar sonido")) {
        .none => {},
        .cancel => confirm_remove.clearRetainingCapacity(),
        .confirm => {
            studio.removeEffect(confirm_remove.items);
            confirm_remove.clearRetainingCapacity();
        },
    }
}
