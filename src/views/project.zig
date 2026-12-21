//! Panel de un proyecto: cabecera (nombre, idioma, pasos) y el paso abierto. ProjectView.swift + ProjectStepBar.swift.
const std = @import("std");
const dvui = @import("dvui");
const builtin = @import("builtin");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const menu = @import("../ui/menu.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const root = @import("root.zig");
const modals = @import("modals.zig");
const writer = @import("../services/writer.zig");
const translation = @import("../tasks/translation.zig");
const story_view = @import("story.zig");
const studio_view = @import("studio.zig");
const video_view = @import("video.zig");
const publish_view = @import("publish.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;
const Step = app.Step;

/// Versiones adaptadas, ordenadas por código de idioma.
fn versions(p: *model.Project) []*model.Story {
    var list: std.ArrayList(*model.Story) = .empty;
    for (p.stories) |*s| if (s.isTranslation()) list.append(kit.frameAlloc(), s) catch {};
    std.mem.sort(*model.Story, list.items, {}, struct {
        fn lt(_: void, x: *model.Story, y: *model.Story) bool {
            return std.mem.order(u8, x.language, y.language) == .lt;
        }
    }.lt);
    return list.items;
}

/// La versión abierta (o el original).
fn currentStory(p: *model.Project) ?*model.Story {
    const lang = app.state.language;
    if (lang.len > 0) for (p.stories) |*s| if (std.mem.eql(u8, s.language, lang)) return s;
    return p.mainStory();
}

pub fn view(p: *model.Project) void {
    const story = currentStory(p);
    const progress = root.storyProgress(story);

    header(p, story, progress);
    if (translation.running != null or translation.error_message != null) translationBanner();
    kit.divider(@src(), .{});
    {
        var c = kit.vstack(@src(), .{ .expand = .both });
        defer c.deinit();
        content(p, story);
    }
    stepShortcuts();
    deleteVersionConfirmation(p, story);
}

// MARK: - Cabecera

fn header(p: *model.Project, story: ?*model.Story, progress: ?model.Progress) void {
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 68 }, .max_size_content = .height(68) });
    defer row.deinit();
    const width = row.data().contentRect().w;

    var ib: [16]u8 = undefined;
    kit.textTile(@src(), p.initials(&ib), T.project_palette[p.colorIndex()], 36, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 14, 1);

    const lang_w = languageMenuWidth(p, story);
    const full_w = stepBarWidth(progress, story != null, false);
    const compact_w = stepBarWidth(progress, story != null, true);
    // Lo que queda para el nombre (mín. 80): como ViewThatFits, la barra completa si cabe.
    const fixed = 36 + 14 + 14 + lang_w + 8;
    const compact = width > 0 and width - fixed - full_w < 80;
    const bar_w = if (compact) compact_w else full_w;
    const title_w = @max(80, width - fixed - bar_w);
    {
        var v = kit.vstack(@src(), .{ .gravity_y = 0.5, .min_size_content = .{ .w = 80, .h = 0 }, .max_size_content = .width(title_w) });
        defer v.deinit();
        kit.text(@src(), p.name, 16, .bold, T.text_primary, .{});
        kit.gap(@src(), 1, 2);
        kit.text(@src(), if (story) |s| s.displayTitle() else "Sin guion", 12, .regular, T.text_muted, .{});
    }
    kit.gap(@src(), 14, 1);
    languageMenu(p, story);
    kit.spacer(@src());
    kit.gap(@src(), 8, 1);
    stepBar(progress, story != null, compact);
}

// MARK: - Idiomas

fn languageTitle(story: ?*model.Story) []const u8 {
    if (story) |s| if (writer.Language.fromCode(s.language)) |l| return l.title();
    return "Español";
}

fn languageMenuWidth(p: *model.Project, story: ?*model.Story) f32 {
    var w: f32 = 12 + 12 + 6 + T.font(12, .semibold).textSize(languageTitle(story)).w + 6 + 9 + 12;
    const n = p.versionCount();
    if (n > 0) w += 6 + T.font(10, .bold).textSize(kit.fmt("+{d}", .{n})).w;
    return w;
}

fn languageMenu(p: *model.Project, story: ?*model.Story) void {
    const s = &app.state;
    const vs = versions(p);
    var t = menu.trigger(@src(), .{
        .background = true,
        .color_fill = T.surface,
        .color_fill_hover = T.surface,
        .color_fill_press = T.selected,
        .corner_radius = Rect.all(8),
        .padding = .{ .x = 12, .w = 12 },
        .min_size_content = .{ .w = 10, .h = 30 },
        .gravity_y = 0.5,
    });
    defer t.deinit();
    {
        var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer row.deinit();
        kit.icon(@src(), "globe", 12, T.accent, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 6, 1);
        kit.text(@src(), languageTitle(story), 12, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
        if (vs.len > 0) {
            kit.gap(@src(), 6, 1);
            kit.text(@src(), kit.fmt("+{d}", .{vs.len}), 10, .bold, T.text_muted, .{ .gravity_y = 0.5 });
        }
        kit.gap(@src(), 6, 1);
        kit.icon(@src(), "chevron-down", 9, T.text_muted, .{ .gravity_y = 0.5 });
    }
    kit.tooltip(@src(), t.data(), "Idioma: el original y sus versiones adaptadas (no literales)");
    const from = t.finish() orelse return;
    var fm = menu.open(@src(), from);
    defer fm.deinit();
    const busy = translation.running != null;
    menu.header(@src(), "Versiones");
    if (menu.item(@src(), "Español · original", .{ .checked = s.language.len == 0 }) != null) {
        s.setLanguage("");
        fm.close();
    }
    for (vs, 0..) |v, i| {
        const lang = writer.Language.fromCode(v.language) orelse continue;
        const label = if (v.translationDone) lang.title() else kit.fmt("{s} · en pausa", .{lang.title()});
        if (menu.item(@src(), label, .{ .checked = std.mem.eql(u8, s.language, v.language), .id = i + 1 }) != null) {
            s.setLanguage(v.language);
            fm.close();
        }
    }
    const original = p.mainStory();
    if (menu.item(@src(), "Crear versión en…", .{ .icon = "plus", .submenu = true, .enabled = original != null and !busy })) |r| {
        var sub = menu.open(@src(), r);
        defer sub.deinit();
        for (writer.Language.all, 0..) |lang, i| {
            var exists = false;
            for (vs) |v| if (std.mem.eql(u8, v.language, lang.code())) {
                exists = true;
            };
            if (exists) continue;
            if (menu.item(@src(), lang.title(), .{ .id = 100 + i }) != null) {
                translation.start(p, lang);
                fm.close();
            }
        }
    }
    if (story) |cur| if (cur.isTranslation()) if (writer.Language.fromCode(cur.language)) |lang| {
        menu.separator(@src());
        if (menu.item(@src(), "Rehacer la adaptación desde cero", .{ .icon = "rotate-cw", .enabled = !busy }) != null) {
            translation.start(p, lang);
            fm.close();
        }
        if (menu.item(@src(), "Eliminar esta versión", .{ .icon = "trash-2", .color = T.danger }) != null) {
            s.confirms_delete_version = true;
            fm.close();
        }
    };
}

fn deleteVersionConfirmation(p: *model.Project, story: ?*model.Story) void {
    const s = &app.state;
    if (!s.confirms_delete_version) return;
    switch (modals.confirm(@src(), "¿Eliminar esta versión?", "Se borran su guion, su audio, su sonido y su video. El original no se toca.", "Eliminar versión")) {
        .none => {},
        .cancel => s.confirms_delete_version = false,
        .confirm => {
            s.confirms_delete_version = false;
            const cur = story orelse return;
            if (!cur.isTranslation()) return;
            if (translation.running) |r| if (std.mem.eql(u8, r.story_id, cur.id)) translation.pause();
            for (p.stories, 0..) |*x, i| if (x == cur) {
                var arena = std.heap.ArenaAllocator.init(s.gpa);
                app.deleteStoryFiles(arena.allocator(), x);
                arena.deinit();
                p.stories = model.removedAt(model.Story, s.alloc(), p.stories, i) catch return;
                break;
            };
            s.setLanguage("");
            s.changed();
        },
    }
}

// MARK: - Adaptación

fn translationBanner() void {
    var outer = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 16, .w = 16, .h = 10 } });
    defer outer.deinit();
    var row = kit.hstack(@src(), .{
        .expand = .horizontal,
        .background = true,
        .color_fill = T.surface,
        .corner_radius = Rect.all(8),
        .padding = .{ .x = 12, .y = 8, .w = 12, .h = 8 },
    });
    defer row.deinit();
    if (translation.running) |r| {
        kit.iconTile(@src(), "globe", T.accent, 24, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 12, 1);
        kit.text(@src(), kit.fmt("Adaptando al {s}…", .{r.language.lower(kit.frameAlloc()) catch ""}), 13, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 12, 1);
        kit.progressBar(@src(), @floatFromInt(r.done), @floatFromInt(@max(r.total, 1)), T.accent, 6, .{ .gravity_y = 0.5, .max_size_content = .width(220), .expand = .none, .min_size_content = .{ .w = 220, .h = 6 } });
        kit.gap(@src(), 12, 1);
        kit.text(@src(), kit.fmt("{d} de {d}", .{ r.done, r.total }), 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        if (kit.button(@src(), .compact, "Pausar", .{ .icon = "pause-fill" }, .{ .gravity_y = 0.5 })) translation.pause();
    } else if (translation.error_message) |e| {
        kit.iconTile(@src(), "circle-alert", T.danger, 24, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 12, 1);
        kit.paragraph(@src(), e, 13, .regular, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 12, 1);
        if (kit.button(@src(), .compact, "Cerrar", .{}, .{ .gravity_y = 0.5 })) translation.clearError();
    }
}

/// Versión a medio adaptar: en curso o en pausa.
fn translationPausedView(p: *model.Project, version: *model.Story) void {
    const s = &app.state;
    const total = (if (p.mainStory()) |o| o.doc().blocks.len else 0) + 1;
    const done = version.translationParts.len;
    const is_running = if (translation.running) |r| std.mem.eql(u8, r.story_id, version.id) else false;
    const lang = writer.Language.fromCode(version.language);

    var outer = kit.vstack(@src(), .{ .expand = .both, .padding = Rect.all(40) });
    defer outer.deinit();
    var v = kit.vstack(@src(), .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    defer v.deinit();
    kit.iconTile(@src(), if (is_running) "globe" else "pause-fill", T.accent, 56, .{ .gravity_x = 0.5 });
    kit.gap(@src(), 1, 16);
    const title = if (is_running) kit.fmt("Adaptando al {s}…", .{if (lang) |l| l.lower(kit.frameAlloc()) catch "" else "idioma"}) else "Adaptación en pausa";
    kit.text(@src(), title, 20, .semibold, T.text_primary, .{ .gravity_x = 0.5 });
    kit.gap(@src(), 1, 16);
    kit.centeredParagraph(@src(), kit.fmt("{d} de {d} partes adaptadas. Lo hecho está guardado: puedes pausar, cerrar la app y reanudar cuando quieras.", .{ done, total }), 14, .regular, T.text_muted, .{ .max_size_content = .width(420), .min_size_content = .{ .w = 420, .h = 0 }, .gravity_x = 0.5, .expand = .none });
    kit.gap(@src(), 1, 16);
    kit.progressBar(@src(), @floatFromInt(done), @floatFromInt(@max(total, 1)), T.accent, 6, .{ .gravity_x = 0.5, .expand = .none, .min_size_content = .{ .w = 260, .h = 6 } });
    kit.gap(@src(), 1, 16);
    var row = kit.hstack(@src(), .{ .gravity_x = 0.5 });
    defer row.deinit();
    if (is_running) {
        if (kit.primary(@src(), "Pausar", .{ .icon = "pause-fill" })) translation.pause();
    } else {
        if (kit.compact(@src(), "Eliminar versión", .{})) s.confirms_delete_version = true;
        kit.gap(@src(), 10, 1);
        if (kit.button(@src(), .primary, "Reanudar", .{ .icon = "play-fill", .tint = T.accent, .enabled = translation.running == null }, .{})) translation.resumeVersion(p, version);
    }
}

// MARK: - Contenido

fn content(p: *model.Project, story: ?*model.Story) void {
    const s = &app.state;
    const st = story orelse {
        if (kit.emptyState(@src(), "file-text-fill", T.ink, "Escribe el guion", "Todo empieza por el guion: cuéntale a la IA la idea y escribirá el roleplay completo. Luego podrás darle voz, sonido y video.", "Generar guion", .{})) s.modal = .generate;
        return;
    };
    if (!st.translationDone) return translationPausedView(p, st);
    switch (s.step()) {
        .script => story_view.view(p, st),
        .voice, .sound => studio_view.view(p, st, s.step()),
        .video => video_view.view(p, st),
        .publish => publish_view.view(p, st),
    }
}

// MARK: - Barra de pasos

const step_title_font = T.font(13, .semibold);
const step_status_font = T.font(10, .medium);

fn stepWidth(step: Step, progress: ?model.Progress, has_story: bool, compact: bool, selected: bool) f32 {
    var buf: [32]u8 = undefined;
    const st = step.status(if (has_story) progress else null, &buf);
    if (compact and !selected) return 6 + 22 + 6;
    const tw = @max(step_title_font.textSize(step.title()).w, step_status_font.textSize(st.text).w);
    return 6 + 22 + 8 + tw + 14;
}

fn stepBarWidth(progress: ?model.Progress, has_story: bool, compact: bool) f32 {
    const sel = app.state.step();
    var w: f32 = @as(f32, if (compact) 8 else 18) * 4;
    for (Step.all) |step| w += stepWidth(step, progress, has_story, compact, step == sel);
    return w;
}

fn stepBar(progress: ?model.Progress, has_story: bool, compact: bool) void {
    const s = &app.state;
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    for (Step.all, 0..) |step, i| {
        if (i > 0) {
            var line = kit.hstack(@src(), .{ .id_extra = i, .background = true, .color_fill = T.divider, .min_size_content = .{ .w = if (compact) 8 else 18, .h = 2 }, .max_size_content = .size(.{ .w = if (compact) 8 else 18, .h = 2 }), .gravity_y = 0.5 });
            line.deinit();
        }
        if (stepButton(step, i, s.step() == step, compact, step.status(if (has_story) progress else null, kit.frameAlloc().alloc(u8, 32) catch return))) s.setStep(step);
    }
}

fn stepButton(step: Step, index: usize, selected: bool, compact: bool, status: Step.Status) bool {
    var b = kit.pressable(@src(), .{
        .id_extra = index,
        .background = true,
        .color_fill = if (selected) T.active_fill else T.content,
        .color_fill_hover = if (selected) T.active_fill else T.hover,
        .color_fill_press = if (selected) T.active_fill else T.hover,
        .color_border = if (selected) T.active_fill else T.divider,
        .border = Rect.all(1),
        .corner_radius = Rect.all(8),
        .padding = .{ .x = 5, .w = if (compact and !selected) 5 else 13 },
        .min_size_content = .{ .w = 10, .h = 38 },
        .max_size_content = .height(38),
        .gravity_y = 0.5,
    });
    defer b.deinit();
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    {
        var tile = kit.hstack(@src(), .{ .gravity_y = 0.5, .min_size_content = .{ .w = 22, .h = 22 }, .max_size_content = .size(.{ .w = 22, .h = 22 }), .background = true, .color_fill = step.color(), .corner_radius = Rect.all(6) });
        kit.icon(@src(), step.icon(), 11, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        const tr = tile.data().borderRectScale();
        tile.deinit();
        if (status.done) checkBadge(tr);
    }
    if (!compact or selected) {
        kit.gap(@src(), 8, 1);
        var v = kit.vstack(@src(), .{ .gravity_y = 0.5 });
        defer v.deinit();
        kit.text(@src(), step.title(), 13, .semibold, if (selected) T.active_text else T.text_primary, .{});
        kit.text(@src(), status.text, 10, .medium, if (selected) T.alpha(T.active_text, 0.75) else if (status.done) T.create else T.text_muted, .{});
    }
    row.deinit();
    const key = kit.fmt("{d}", .{index + 1});
    kit.tooltip(@src(), b.data(), kit.fmt("{s} · {s} ({s}{s})", .{ step.title(), status.text, if (builtin.os.tag == .macos) "Cmd+" else "Ctrl+", key }));
    return b.clicked();
}

/// Marca verde ✓ en la esquina inferior derecha del icono del paso (desplazada 4 pt).
fn checkBadge(tile: dvui.RectScale) void {
    const s = tile.s;
    const size: f32 = 11 * s;
    const r = dvui.Rect.Physical{ .x = tile.r.x + tile.r.w - size + 4 * s, .y = tile.r.y + tile.r.h - size + 4 * s, .w = size, .h = size };
    r.fill(.all(size / 2), .{ .color = T.white, .fade = 1 });
    const inner = r.insetAll(1.5 * s);
    inner.fill(.all(inner.w / 2), .{ .color = T.create, .fade = 1 });
    // ✓ dibujado a mano (trazo blanco).
    const p1: dvui.Point.Physical = .{ .x = inner.x + inner.w * 0.27, .y = inner.y + inner.h * 0.52 };
    const p2: dvui.Point.Physical = .{ .x = inner.x + inner.w * 0.44, .y = inner.y + inner.h * 0.69 };
    const p3: dvui.Point.Physical = .{ .x = inner.x + inner.w * 0.74, .y = inner.y + inner.h * 0.34 };
    dvui.Path.stroke(.{ .points = &.{ p1, p2, p3 } }, .{ .thickness = 1.3 * s, .color = T.white });
}

/// ⌘1…⌘5: cambiar de paso.
fn stepShortcuts() void {
    const s = &app.state;
    if (s.modal != .none) return;
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        const k = e.evt.key;
        if (k.action != .down or !k.mod.command()) continue;
        const idx: ?usize = switch (k.code) {
            .one => 0,
            .two => 1,
            .three => 2,
            .four => 3,
            .five => 4,
            else => null,
        };
        if (idx) |i| {
            s.setStep(Step.all[i]);
            e.handled = true;
        }
    }
}
