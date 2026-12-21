//! Ajustes globales: barra lateral + páginas.
//! SettingsModal.swift, SettingsTab.swift, SettingsPages.swift, PromptSettingsPage.swift,
//! ElevenLabsSettingsPage.swift, EffectsSettingsPage.swift, APIKeyField.swift.
const std = @import("std");
const dvui = @import("dvui");
const assets = @import("assets");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const menu = @import("../ui/menu.zig");
const app = @import("../app.zig");
const modals = @import("modals.zig");
const store = @import("../core/store.zig");
const script = @import("../core/script.zig");
const text = @import("../core/text.zig");
const ai = @import("../services/ai.zig");
const eleven = @import("../services/elevenlabs.zig");
const writer = @import("../services/writer.zig");
const P = @import("../services/prompts_gen.zig");
const layer = @import("../studio/layer.zig");
const center = @import("../video/render_center.zig");
const native = @import("../platform/native.zig");
const jobs = @import("../jobs.zig");
const audio = @import("../audio.zig");

const Rect = dvui.Rect;
const Src = std.builtin.SourceLocation;
const gpa = std.heap.c_allocator;

// MARK: - Pestañas

const Tab = enum {
    ai_provider,
    prompt,
    narration,
    eleven_labs,
    effects,
    @"export",

    fn title(t: Tab) []const u8 {
        return switch (t) {
            .ai_provider => "AI Provider",
            .prompt => "Prompt",
            .narration => "Narración",
            .eleven_labs => "ElevenLabs",
            .effects => "Efectos",
            .@"export" => "Export",
        };
    }

    fn icon(t: Tab) []const u8 {
        return switch (t) {
            .ai_provider => "cpu",
            .prompt => "text-quote", // SF "text.quote"
            .narration => "audio-waveform",
            .eleven_labs => "volume-2",
            .effects => "layers",
            .@"export" => "share",
        };
    }

    fn color(t: Tab) dvui.Color {
        return switch (t) {
            .ai_provider => T.pause,
            .prompt => T.ink,
            .narration => T.voice,
            .eleven_labs => T.question,
            .effects => T.layer,
            .@"export" => T.publish,
        };
    }

    fn sections(t: Tab) []const []const u8 {
        return switch (t) {
            .ai_provider => &.{ "Proveedor", "Generación" },
            .prompt => &.{ "Prompt del sistema", "Variables", "Formato de salida" },
            .narration => &.{ "Voz", "Estilo" },
            .eleven_labs => &.{ "Cuenta", "Modelo y voz", "Probar", "Segmentos" },
            .effects => &.{ "Sonidos", "Probar", "Espacial" },
            .@"export" => &.{ "Videos", "Formato" },
        };
    }

    fn matches(t: Tab, query: []const u8) bool {
        const q = std.mem.trim(u8, query, " ");
        if (q.len == 0) return true;
        if (containsInsensitive(t.title(), q)) return true;
        for (t.sections()) |s| if (containsInsensitive(s, q)) return true;
        return false;
    }
};

const Group = struct { title: []const u8, tabs: []const Tab };
const groups = [_]Group{
    .{ .title = "Inteligencia artificial", .tabs = &.{ .ai_provider, .prompt } },
    .{ .title = "Audio", .tabs = &.{ .narration, .eleven_labs, .effects } },
    .{ .title = "Salida", .tabs = &.{.@"export"} },
};

fn containsInsensitive(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// MARK: - Estado

const Status = union(enum) {
    idle,
    working,
    success: []const u8,
    failure: []const u8,

    fn set(s: *Status, new: Status) void {
        switch (s.*) {
            .success, .failure => |m| gpa.free(m),
            else => {},
        }
        s.* = switch (new) {
            .success => |m| .{ .success = gpa.dupe(u8, m) catch "" },
            .failure => |m| .{ .failure = gpa.dupe(u8, m) catch "" },
            else => new,
        };
    }
};

const State = struct {
    open: bool = false,
    tab: Tab = .ai_provider,
    section: ?[]const u8 = null,
    /// Sección a la que hay que desplazarse en el próximo cuadro.
    scroll_target: ?[]const u8 = null,
    scroll_frames: u8 = 0,
    scroll_reset: bool = false,
    scroll: dvui.ScrollInfo = .{},
    query: std.ArrayList(u8) = .empty,

    // AI Provider
    cred_provider: ?ai.Provider = null,
    provider_key: std.ArrayList(u8) = .empty,
    provider_model: std.ArrayList(u8) = .empty,
    ollama_url: std.ArrayList(u8) = .empty,
    // API keys visibles (se ocultan al salir)
    revealed: [2]bool = .{ false, false },
    copied_until: [2]i64 = .{ 0, 0 },

    // Prompt
    prompt: std.ArrayList(u8) = .empty,
    restore_confirm: bool = false,

    // ElevenLabs
    eleven_key: std.ArrayList(u8) = .empty,
    voice_id: std.ArrayList(u8) = .empty,
    sample: std.ArrayList(u8) = .empty,
    key_edited_ms: i64 = 0,
    lists_for: ?[]u8 = null,
    lists_arena: ?*std.heap.ArenaAllocator = null,
    models: []const eleven.Model = &.{},
    voices: []const eleven.Voice = &.{},
    loading_lists: bool = false,
    list_error: ?[]u8 = null,
    connection: Status = .idle,
    preview: Status = .idle,

    // Efectos
    fx_prompt: std.ArrayList(u8) = .empty,
    fx_duration: f64 = 2,
    fx_status: Status = .idle,

    // Reproductor de las pruebas
    player: audio.Player = .{},
    audio_path: ?[]u8 = null,
    audio_duration: f64 = 0,
};

var st: State = .{};

fn fieldA() std.mem.Allocator {
    return kit.fieldAllocator();
}

fn setBuf(b: *std.ArrayList(u8), v: []const u8) void {
    b.clearRetainingCapacity();
    b.appendSlice(fieldA(), v) catch {};
}

fn trimmed(b: *const std.ArrayList(u8)) []const u8 {
    return std.mem.trim(u8, b.items, " \t\r\n");
}

fn prefs() *store.Prefs {
    return &app.state.prefs;
}

/// Carga los valores guardados al abrir los ajustes.
fn load() void {
    st.open = true;
    st.revealed = .{ false, false };
    st.cred_provider = null;
    st.query.clearRetainingCapacity();
    st.section = st.tab.sections()[0];
    st.scroll_reset = true;
    const a = dvui.currentWindow().arena();
    setBuf(&st.eleven_key, store.Keys.read(a, eleven.key_account));
    setBuf(&st.voice_id, prefs().str("elevenlabs.voiceId", ""));
    if (st.sample.items.len == 0) setBuf(&st.sample, "[whispers] Hola… ¿me oyes bien? [soft laugh] Jejeje… Qué bien que estés aquí. [sighs] Ven, acércate un poquito más…");
    if (st.fx_prompt.items.len == 0) setBuf(&st.fx_prompt, "cuchara golpeando suavemente un plato de cerámica");
    setBuf(&st.prompt, writer.currentTemplate(prefs()));
    st.connection.set(.idle);
}

/// Se llama cada cuadro en el que los ajustes no están abiertos.
pub fn closed() void {
    if (!st.open) return;
    st.open = false;
    st.revealed = .{ false, false };
    st.player.stop();
}

// MARK: - Modal

pub fn modal() void {
    if (!st.open) load();
    var o = modals.Overlay.begin(@src(), 1400, null);
    const win = dvui.windowRect();
    const h = win.h - 44 - 32;
    {
        var row = kit.hstack(@src(), .{ .expand = .both, .min_size_content = .{ .w = 10, .h = h } });
        defer row.deinit();
        sidebar(h);
        kit.vdivider(@src(), .{ .color_fill = T.divider });
        content();
    }
    if (o.end()) app.state.modal = .none;
    if (st.restore_confirm) {
        switch (modals.confirm(@src(), "¿Restaurar el prompt predeterminado?", "Se perderán tus cambios en el prompt.", "Restaurar")) {
            .none => {},
            .cancel => st.restore_confirm = false,
            .confirm => {
                st.restore_confirm = false;
                setBuf(&st.prompt, writer.default_system_prompt);
                savePrompt();
            },
        }
    }
}

fn select(tab: Tab, section: ?[]const u8) void {
    if (tab != st.tab) st.scroll_reset = true;
    st.tab = tab;
    st.section = section orelse tab.sections()[0];
    // Como Swift: al cambiar de sección (también al cambiar de pestaña) se hace scrollTo(sección, .top).
    // Se repite unos frames para que la página nueva ya tenga su alto real.
    st.scroll_target = st.section;
    st.scroll_frames = 3;
}

// MARK: - Barra lateral

fn sidebar(h: f32) void {
    // Esquinas izquierdas redondeadas como la tarjeta del modal (si no, el fondo las tapa).
    var side = kit.vstack(@src(), .{ .min_size_content = .{ .w = 300, .h = h }, .max_size_content = .width(300), .expand = .vertical, .background = true, .color_fill = T.surface, .corner_radius = .{ .x = T.panel_radius, .h = T.panel_radius } });
    defer side.deinit();
    {
        var head = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 22, .y = 24, .w = 22, .h = 16 } });
        defer head.deinit();
        _ = dvui.image(@src(), .{ .source = .{ .imageFile = .{ .bytes = assets.logo_png, .name = "logo" } } }, .{
            .min_size_content = .{ .w = 44, .h = 44 },
            .max_size_content = .size(.{ .w = 44, .h = 44 }),
            .corner_radius = Rect.all(10),
            .gravity_y = 0.5,
        });
        kit.gap(@src(), 12, 1);
        var v = kit.vstack(@src(), .{ .gravity_y = 0.5 });
        defer v.deinit();
        kit.text(@src(), "Ajustes", 18, .bold, T.text_primary, .{});
        kit.gap(@src(), 1, 2);
        kit.text(@src(), "Sumaki", 13, .regular, T.text_muted, .{});
    }
    {
        var pad = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 16, .w = 16, .h = 12 } });
        defer pad.deinit();
        var field = kit.hstack(@src(), .{ .expand = .horizontal, .background = true, .color_fill = T.content, .corner_radius = Rect.all(8), .padding = .{ .x = 12, .w = 8 }, .min_size_content = .{ .w = 10, .h = 38 } });
        defer field.deinit();
        kit.icon(@src(), "search", 15, T.text_muted, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        var te = kit.textField(@src(), &st.query, "Buscar", 15, .{ .color_fill = T.content, .padding = .{ .y = 8, .h = 8 }, .corner_radius = .{}, .gravity_y = 0.5 });
        te.deinit();
        if (st.query.items.len > 0) {
            if (kit.iconButton(@src(), "circle-x-fill", 14, T.text_muted, .{ .gravity_y = 0.5, .padding = Rect.all(2) })) st.query.clearRetainingCapacity();
        }
    }
    var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .hide }, .{ .expand = .both, .background = false });
    defer scroll.deinit();
    var list = kit.vstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 16, .w = 16, .h = 16 } });
    defer list.deinit();
    var shown: usize = 0;
    // La pestaña puede cambiar a mitad del bucle (clic): se dibuja la del principio del cuadro.
    const current = st.tab;
    for (groups, 0..) |g, gi| {
        var any = false;
        for (g.tabs) |t| any = any or t.matches(st.query.items);
        if (!any) continue;
        if (shown > 0) kit.gap(@src(), 1, 10 + 2);
        shown += 1;
        kit.sectionLabel(@src(), g.title, .{ .id_extra = gi, .margin = .{ .x = 12, .y = 8, .w = 12, .h = 8 + 2 } });
        for (g.tabs) |t| {
            if (!t.matches(st.query.items)) continue;
            navItem(t, t == current);
            if (t == current) for (t.sections(), 0..) |sec, si| subItem(t, sec, si);
        }
    }
    if (shown == 0) kit.text(@src(), "Sin resultados", 14, .regular, T.text_muted, .{ .margin = Rect.all(12) });
}

fn navItem(t: Tab, sel: bool) void {
    var b = kit.pressable(@src(), .{
        .id_extra = @intFromEnum(t),
        .expand = .horizontal,
        .min_size_content = .{ .w = 10, .h = 46 },
        .padding = .{ .x = 8, .w = 8 },
        .margin = .{ .h = 2 },
        .corner_radius = Rect.all(8),
        .background = true,
        .color_fill = if (sel) T.active_fill else T.clear,
        .color_fill_hover = if (sel) T.active_fill else T.hover,
        .color_fill_press = if (sel) T.active_fill else T.hover,
    });
    defer b.deinit();
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer row.deinit();
    kit.iconTile(@src(), t.icon(), t.color(), 28, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 12, 1);
    kit.text(@src(), t.title(), 15, .semibold, if (sel) T.active_text else T.text_primary, .{ .gravity_y = 0.5 });
    if (b.clicked()) select(t, null);
}

fn subItem(t: Tab, title: []const u8, i: usize) void {
    const sel = std.mem.eql(u8, st.section orelse t.sections()[0], title);
    var b = kit.pressable(@src(), .{ .id_extra = i, .expand = .horizontal, .min_size_content = .{ .w = 10, .h = 34 }, .padding = .{ .x = 30 }, .margin = .{ .h = 2 }, .background = false });
    defer b.deinit();
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer row.deinit();
    {
        var dot = kit.hstack(@src(), .{ .min_size_content = .{ .w = 6, .h = 6 }, .max_size_content = .size(.{ .w = 6, .h = 6 }), .background = true, .color_fill = if (sel) T.active_text else T.field_border, .corner_radius = Rect.all(3), .gravity_y = 0.5 });
        dot.deinit();
    }
    kit.gap(@src(), 12, 1);
    kit.text(@src(), title, 14, if (sel) .semibold else .regular, if (sel or b.hovered()) T.text_primary else T.text_muted, .{ .gravity_y = 0.5 });
    if (b.clicked()) select(t, title);
}

// MARK: - Contenido

fn content() void {
    var col = kit.vstack(@src(), .{ .expand = .both, .background = true, .color_fill = T.content, .corner_radius = .{ .y = T.panel_radius, .w = T.panel_radius } });
    defer col.deinit();
    if (modals.header(@src(), st.tab.title())) app.state.modal = .none;
    if (st.scroll_reset) {
        st.scroll.viewport.y = 0;
        st.scroll_reset = false;
    }
    var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &st.scroll, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .id_extra = @intFromEnum(st.tab) });
    defer scroll.deinit();
    var c = kit.column(@src(), 720 + 64, .{ .x = 32, .y = 24, .w = 32, .h = 24 }, .{});
    defer c.deinit();
    page_top = c.inner.data().contentRectScale().r.y;
    switch (st.tab) {
        .ai_provider => aiProviderPage(),
        .prompt => promptPage(),
        .narration => narrationPage(),
        .eleven_labs => elevenLabsPage(),
        .effects => effectsPage(),
        .@"export" => exportPage(),
    }
}

var page_top: f32 = 0;

// MARK: - Piezas comunes

const Section = struct {
    outer: *dvui.BoxWidget,
    card: *dvui.BoxWidget,
    name: []const u8,

    fn end(s: Section) void {
        s.card.deinit();
        // Desplazamiento pedido desde la barra lateral: la sección queda arriba.
        if (st.scroll_target) |target| if (std.mem.eql(u8, target, s.name)) {
            const rs = s.outer.data().borderRectScale();
            st.scroll.viewport.y = @min(@max((rs.r.y - page_top) / rs.s + 24, 0), st.scroll.scrollMax(.vertical));
            if (st.scroll_frames > 0) st.scroll_frames -= 1 else st.scroll_target = null;
            dvui.refresh(null, @src(), null);
        };
        s.outer.deinit();
    }
};

fn settingsSection(src: Src, title: []const u8) Section {
    const outer = kit.vstack(src, .{ .expand = .horizontal, .padding = .{ .y = 18, .h = 18 } });
    kit.text(@src(), title, 22, .bold, T.text_primary, .{ .margin = .{ .h = 12 } });
    const c = kit.vstack(@src(), .{ .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(T.card_radius), .padding = .{ .x = 18, .y = 6, .w = 18, .h = 6 } });
    return .{ .outer = outer, .card = c, .name = title };
}

/// Fila: etiqueta (y detalle) a la izquierda, control a la derecha. Devuelve la caja del control.
/// El texto se ajusta al ancho que deja el control (medido en el cuadro anterior).
const Row = struct {
    row: *dvui.BoxWidget,
    control: *dvui.BoxWidget,

    fn end(r: Row) void {
        // Tamaño mínimo del control en el cuadro anterior (lo que necesita, no lo que le tocó).
        const w = if (dvui.minSizeGet(r.control.data().id)) |ms| ms.w else 200;
        const id = r.row.data().id;
        const old = dvui.dataGet(null, id, "cw", f32);
        if (old == null or @abs(old.? - w) > 0.5) {
            dvui.dataSet(null, id, "cw", w);
            dvui.refresh(null, @src(), id);
        }
        r.control.deinit();
        r.row.deinit();
    }
};

fn settingsRow(src: Src, label: []const u8, detail: ?[]const u8) Row {
    return settingsRowId(src, 0, label, detail);
}

fn settingsRowId(src: Src, id_extra: usize, label: []const u8, detail: ?[]const u8) Row {
    const r = kit.hstack(src, .{ .id_extra = id_extra, .expand = .horizontal, .padding = .{ .y = 10, .h = 10 }, .min_size_content = .{ .w = 10, .h = 58 - 20 } });
    const cw = dvui.dataGet(null, r.data().id, "cw", f32) orelse 200;
    // HStack(spacing: 16) { texto; Spacer(minLength: 16); control }: 48 pt mínimo entre texto y control.
    const lw = @max(r.data().contentRect().w - cw - 48, 60);
    {
        // Ancho fijo: con .expand dvui ignora el máximo y el texto invadiría el hueco hasta el control.
        var v = kit.vstack(@src(), .{ .gravity_y = 0.5, .min_size_content = .{ .w = lw, .h = 1 }, .max_size_content = .width(lw) });
        defer v.deinit();
        kit.paragraph(@src(), label, 15, .medium, T.text_primary, .{});
        if (detail) |d| {
            // VStack(spacing: 2) + la diferencia de interlineado entre SF e Inter: 21 pt entre líneas base, como en Swift.
            kit.gap(@src(), 1, 4);
            // Inter a 13 pt es ~2,2 % más estrecha que SF Pro: se acorta la línea en la misma proporción
            // para que el texto corte en las mismas palabras que en Swift.
            kit.paragraph(@src(), d, 13, .regular, T.text_muted, .{ .expand = .none, .min_size_content = .{ .w = lw * 0.978, .h = 1 }, .max_size_content = .width(lw * 0.978) });
        }
    }
    var spacer = kit.hstack(@src(), .{ .expand = .horizontal, .min_size_content = .{ .w = 16, .h = 1 } });
    spacer.deinit();
    const c = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    return .{ .row = r, .control = c };
}

fn description(src: Src, str: []const u8) void {
    kit.paragraph(src, str, 14, .regular, T.text_muted, .{});
}

/// Campo gris con borde (`settingsFieldStyle`). Devuelve true si el texto ha cambiado.
fn settingsField(src: Src, buf: *std.ArrayList(u8), placeholder: []const u8, w: f32, font: dvui.Font, secure: bool) bool {
    const before = std.hash.Wyhash.hash(0, buf.items);
    var te = dvui.widgetAlloc(dvui.TextEntryWidget);
    te.init(src, .{
        .text = .{ .array_list = .{ .backing = buf, .allocator = fieldA() } },
        .placeholder = placeholder,
        .password_char = if (secure) "•" else null,
    }, .{
        .background = true,
        .color_fill = T.field,
        .color_border = T.field_border,
        .border = Rect.all(1),
        .corner_radius = Rect.all(8),
        .padding = .{ .x = 12, .y = 10, .w = 12, .h = 10 },
        .margin = .{},
        .font = font,
        .color_text = T.text_primary,
        .min_size_content = .{ .w = w - 24, .h = 18 },
        .max_size_content = .width(w - 24),
        .gravity_y = 0.5,
    });
    te.processEvents();
    te.draw();
    te.deinit();
    return std.hash.Wyhash.hash(0, buf.items) != before;
}

/// Botón gris con menú (`MenuPicker`). Devuelve el índice elegido.
fn menuPicker(src: Src, current: []const u8, options: []const []const u8, id: usize) ?usize {
    var t = menu.trigger(src, .{
        .id_extra = id,
        .background = true,
        .color_fill = T.content,
        .color_fill_hover = T.content,
        .color_fill_press = T.selected,
        .color_border = T.divider,
        .border = Rect.all(1),
        .corner_radius = Rect.all(9),
        // Derecha: 18 pt hasta las flechas, que llevan ~4 pt de margen propio dentro de su caja.
        .padding = .{ .x = 17, .w = 14 },
        .min_size_content = .{ .w = 10, .h = 38 },
        .gravity_y = 0.5,
    });
    defer t.deinit();
    {
        var r = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer r.deinit();
        kit.text(@src(), current, 15, .medium, T.text_primary, .{ .gravity_y = 0.5 });
        // SF "chevron.up.chevron.down" 11 semibold: 9×11 pt, a 8 pt del texto (la caja del icono suma ~4 pt).
        kit.gap(@src(), 5, 1);
        kit.icon(@src(), "chevrons-up-down", 16.5, T.text_primary, .{ .gravity_y = 0.5 });
    }
    const from = t.finish() orelse return null;
    var fm = menu.open(@src(), from);
    defer fm.deinit();
    var chosen: ?usize = null;
    for (options, 0..) |o, i| {
        if (menu.item(@src(), o, .{ .id = i, .checked = std.mem.eql(u8, o, current) }) != null) {
            chosen = i;
            fm.close();
        }
    }
    return chosen;
}

/// `SliderControl`: deslizador de 180 y el valor a la derecha.
fn sliderControl(src: Src, key: []const u8, default: f64, comptime format: []const u8, scale: f64) void {
    var r = kit.hstack(src, .{ .gravity_y = 0.5 });
    defer r.deinit();
    var v = prefs().float(key, default);
    if (kit.slider(@src(), &v, 0, 1, 180, T.accent, .{})) prefs().setFloat(key, v);
    kit.gap(@src(), 12, 1);
    var hold = kit.hstack(@src(), .{ .min_size_content = .{ .w = 44, .h = 1 }, .gravity_y = 0.5 });
    defer hold.deinit();
    kit.text(@src(), kit.fmt(format, .{v * scale}), 14, .regular, T.text_muted, .{ .gravity_x = 1, .gravity_y = 0.5 });
}

fn toggle(src: Src, key: []const u8, default: bool) void {
    var v = prefs().boolean(key, default);
    if (kit.toggleSwitchRegular(src, "", &v, T.create, .{})) prefs().setBool(key, v);
}

fn intStepper(src: Src, label: []const u8, key: []const u8, default: i64, min: i64, max: i64, step: i64) void {
    var v: f64 = @floatFromInt(prefs().int(key, default));
    if (kit.stepperFont(src, label, T.font(15, .regular), &v, @floatFromInt(min), @floatFromInt(max), @floatFromInt(step), .{})) {
        prefs().setInt(key, @intFromFloat(v));
    }
}

fn thousands(n: i64) []const u8 {
    const buf = dvui.currentWindow().arena().alloc(u8, 32) catch return "";
    return text.thousands(buf, @intCast(@max(n, 0)));
}

fn statusLabel(src: Src, s: Status) void {
    switch (s) {
        .idle => {},
        .working => studioSpinner(src),
        .success => |m| labelWithIcon(src, "circle-check-fill", m, T.create),
        .failure => |m| labelWithIcon(src, "octagon-x-fill", m, T.danger),
    }
}

fn studioSpinner(src: Src) void {
    _ = src;
    @import("studio.zig").spinner(16);
}

fn labelWithIcon(src: Src, icon_name: []const u8, str: []const u8, color: dvui.Color) void {
    var r = kit.hstack(src, .{ .gravity_y = 0.5, .max_size_content = .width(420) });
    defer r.deinit();
    kit.icon(@src(), icon_name, 13, color, .{ .gravity_y = 0 });
    kit.gap(@src(), 6, 1);
    kit.paragraph(@src(), str, 13, .regular, color, .{ .expand = .none, .max_size_content = .width(400) });
}

/// Campo de API key con mostrar/ocultar y copiar. `slot` distingue los dos campos.
fn apiKeyField(src: Src, buf: *std.ArrayList(u8), placeholder: []const u8, slot: usize) bool {
    var r = kit.hstack(src, .{ .gravity_y = 0.5 });
    defer r.deinit();
    const revealed = st.revealed[slot];
    const changed = settingsField(@src(), buf, placeholder, 280, if (revealed) T.mono(13, false) else T.font(15, .regular), !revealed);
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = if (revealed) "eye-off" else "eye" }, .{ .gravity_y = 0.5 })) st.revealed[slot] = !revealed;
    kit.gap(@src(), 8, 1);
    const now = std.time.milliTimestamp();
    const copied = now < st.copied_until[slot];
    if (copied) dvui.refresh(null, @src(), null);
    if (kit.button(@src(), .compact, "", .{ .icon = if (copied) "check" else "copy", .enabled = trimmed(buf).len > 0 }, .{ .gravity_y = 0.5 })) {
        dvui.clipboardTextSet(trimmed(buf));
        st.copied_until[slot] = now + 1500;
    }
    return changed;
}

// MARK: - AI Provider

fn currentProvider() ai.Provider {
    return ai.Provider.fromString(prefs().str("ai.provider", "")) orelse .claude;
}

fn aiProviderPage() void {
    const provider = currentProvider();
    if (st.cred_provider != provider) {
        st.cred_provider = provider;
        const a = dvui.currentWindow().arena();
        setBuf(&st.provider_key, store.Keys.read(a, @tagName(provider)));
        var kb: [64]u8 = undefined;
        setBuf(&st.provider_model, prefs().str(ai.Settings.modelKey(&kb, provider), ""));
        setBuf(&st.ollama_url, prefs().str("ai.ollamaURL", ai.default_ollama_url));
    }
    {
        const s = settingsSection(@src(), "Proveedor");
        defer s.end();
        {
            const r = settingsRow(@src(), "Proveedor de IA", null);
            defer r.end();
            if (providerMenu(@src(), provider, 0)) |p| prefs().setStr("ai.provider", @tagName(p));
        }
        if (provider.needsKey()) {
            const r = settingsRow(@src(), "API key", if (trimmed(&st.provider_key).len == 0) "No configurada" else "Guardada en este Mac");
            defer r.end();
            if (apiKeyField(@src(), &st.provider_key, provider.keyPlaceholder(), 0)) {
                store.Keys.save(gpa, @tagName(provider), trimmed(&st.provider_key)) catch {};
            }
        } else {
            const r = settingsRow(@src(), "URL del servidor", null);
            defer r.end();
            if (settingsField(@src(), &st.ollama_url, ai.default_ollama_url, 280, T.font(15, .regular), false)) prefs().setStr("ai.ollamaURL", st.ollama_url.items);
        }
        {
            const r = settingsRow(@src(), "Modelo", kit.fmt("Vacío = {s}", .{provider.defaultModel()}));
            defer r.end();
            if (settingsField(@src(), &st.provider_model, provider.defaultModel(), 280, T.font(15, .regular), false)) {
                var kb: [64]u8 = undefined;
                prefs().setStr(ai.Settings.modelKey(&kb, provider), st.provider_model.items);
            }
        }
    }
    {
        const s = settingsSection(@src(), "Generación");
        defer s.end();
        const plan = writer.plan(prefs());
        {
            const r = settingsRow(@src(), "Duración del guion", kit.fmt("≈ {s} palabras en {d} bloques de ~{d} palabras.", .{ thousands(plan.totalWords()), plan.blockCount(), script.Plan.words_per_block }));
            defer r.end();
            intStepper(@src(), kit.fmt("{d} min", .{plan.minutes}), "script.minutes", script.Plan.default_minutes, 5, 60, 5);
        }
        {
            const r = settingsRow(@src(), "Temperatura", "Más alto = respuestas más creativas.");
            defer r.end();
            sliderControl(@src(), "ai.temperature", ai.default_temperature, "{d:.2}", 1);
        }
        {
            const max_tokens = prefs().int("ai.maxTokens", ai.default_max_tokens);
            const needed = plan.estimatedTokens();
            const detail = if (max_tokens < needed)
                kit.fmt("⚠︎ Para {d} min se necesitan ~{s}. El guion saldrá cortado.", .{ plan.minutes, thousands(needed) })
            else
                kit.fmt("Para {d} min se necesitan ~{s}.", .{ plan.minutes, thousands(needed) });
            const r = settingsRow(@src(), "Máximo de tokens", detail);
            defer r.end();
            intStepper(@src(), thousands(max_tokens), "ai.maxTokens", ai.default_max_tokens, 1000, 64000, 1000);
        }
    }
}

fn providerMenu(src: Src, current: ai.Provider, id: usize) ?ai.Provider {
    var titles: [ai.Provider.all.len][]const u8 = undefined;
    for (ai.Provider.all, 0..) |p, i| titles[i] = p.title();
    const i = menuPicker(src, current.title(), &titles, id) orelse return null;
    return ai.Provider.all[i];
}

// MARK: - Prompt

fn isDefaultPrompt() bool {
    return std.mem.eql(u8, trimmed(&st.prompt), std.mem.trim(u8, writer.default_system_prompt, " \t\r\n"));
}

fn savePrompt() void {
    // Si coincide con el predeterminado no se guarda: así recibe futuras mejoras.
    prefs().setStr(writer.prompt_storage_key, if (isDefaultPrompt()) "" else st.prompt.items);
}

fn planVars(a: std.mem.Allocator, plan: script.Plan) [4][2][]const u8 {
    return .{
        .{ "minutos", std.fmt.allocPrint(a, "{d}", .{plan.minutes}) catch "" },
        .{ "palabras", std.fmt.allocPrint(a, "{d}", .{plan.totalWords()}) catch "" },
        .{ "bloques", std.fmt.allocPrint(a, "{d}", .{plan.blockCount()}) catch "" },
        .{ "palabras_por_bloque", std.fmt.allocPrint(a, "{d}", .{script.Plan.words_per_block}) catch "" },
    };
}

fn promptPage() void {
    const a = dvui.currentWindow().arena();
    const plan = writer.plan(prefs());
    const vars = planVars(a, plan);
    {
        const s = settingsSection(@src(), "Prompt del sistema");
        defer s.end();
        description(@src(), "Instrucciones de estilo, narrativa y etiquetas de ElevenLabs que recibe la IA en cada guion. Se guarda automáticamente.");
        kit.gap(@src(), 1, 12);
        const before = std.hash.Wyhash.hash(0, st.prompt.items);
        var te = kit.textArea(@src(), &st.prompt, "", 13, 460, .{
            .font = T.mono(13, false),
            .corner_radius = Rect.all(8),
            .border = Rect.all(1),
            .color_border = T.field_border,
            .padding = Rect.all(10),
            .max_size_content = .height(460),
        });
        te.deinit();
        if (std.hash.Wyhash.hash(0, st.prompt.items) != before) savePrompt();
        kit.gap(@src(), 1, 12);
        var r = kit.hstack(@src(), .{ .expand = .horizontal });
        defer r.deinit();
        const def = isDefaultPrompt();
        kit.text(@src(), if (def) "Usando el prompt predeterminado" else "Prompt personalizado", 13, .regular, if (def) T.text_muted else T.accent, .{ .gravity_y = 0.5 });
        kit.spacer(@src());
        if (kit.button(@src(), .secondary, "Restaurar predeterminado", .{ .enabled = !def }, .{})) st.restore_confirm = true;
    }
    {
        const s = settingsSection(@src(), "Variables");
        defer s.end();
        description(@src(), "Escríbelas en el prompt y se sustituyen al generar. Valores actuales:");
        kit.gap(@src(), 1, 8);
        for (writer.variable_help, 0..) |v, i| {
            const r = settingsRowId(@src(), i, v[0], v[1]);
            defer r.end();
            const name = std.mem.trim(u8, v[0], "{}");
            var value: []const u8 = "";
            for (vars) |pair| if (std.mem.eql(u8, pair[0], name)) {
                value = pair[1];
            };
            kit.text(@src(), value, 15, .medium, T.text_primary, .{ .gravity_y = 0.5 });
        }
    }
    {
        const s = settingsSection(@src(), "Formato de salida");
        defer s.end();
        description(@src(), "Se añade siempre al final del prompt y no se puede editar: la app lo necesita para separar el guion en bloques.");
        kit.gap(@src(), 1, 12);
        var box = kit.vstack(@src(), .{ .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(8), .border = Rect.all(1), .color_border = T.divider, .padding = Rect.all(12) });
        defer box.deinit();
        const rendered = ai.render(a, P.PromptLibrary_outputFormat, &vars) catch P.PromptLibrary_outputFormat;
        var tl = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .background = false, .padding = .{}, .margin = .{}, .expand = .horizontal });
        tl.addText(rendered, .{ .font = T.mono(13, false), .color_text = T.text_primary });
        tl.deinit();
    }
}

// MARK: - Narración

fn narrationPage() void {
    {
        const s = settingsSection(@src(), "Voz");
        defer s.end();
        {
            const r = settingsRow(@src(), "Velocidad", null);
            defer r.end();
            sliderControl(@src(), "narration.speed", 0.5, "{d:.0}%", 100);
        }
        {
            const r = settingsRow(@src(), "Tono", null);
            defer r.end();
            sliderControl(@src(), "narration.pitch", 0.5, "{d:.0}%", 100);
        }
    }
    {
        const s = settingsSection(@src(), "Estilo");
        defer s.end();
        const r = settingsRow(@src(), "Susurro", "Narración en voz baja, estilo ASMR.");
        defer r.end();
        toggle(@src(), "narration.whisper", true);
    }
}

// MARK: - ElevenLabs

fn elevenKey() []const u8 {
    return trimmed(&st.eleven_key);
}

fn selectedModel() ?eleven.Model {
    const id = prefs().str("elevenlabs.modelId", eleven.default_model);
    for (st.models) |m| if (std.mem.eql(u8, m.model_id, id)) return m;
    return null;
}

fn selectedVoice() ?eleven.Voice {
    for (st.voices) |v| if (std.mem.eql(u8, v.voice_id, st.voice_id.items)) return v;
    return null;
}

fn voiceTitle(v: eleven.Voice) []const u8 {
    return if (v.category.len > 0) kit.fmt("{s} · {s}", .{ v.name, v.category }) else v.name;
}

fn elevenLabsPage() void {
    maybeLoadLists();
    const key = elevenKey();
    {
        const s = settingsSection(@src(), "Cuenta");
        defer s.end();
        {
            const r = settingsRow(@src(), "API key", if (key.len == 0) "No configurada" else "Guardada en este Mac");
            defer r.end();
            if (apiKeyField(@src(), &st.eleven_key, "sk_…", 1)) {
                store.Keys.save(gpa, eleven.key_account, elevenKey()) catch {};
                st.connection.set(.idle);
                st.key_edited_ms = std.time.milliTimestamp();
            }
        }
        {
            const r = settingsRow(@src(), "Conexión", null);
            defer r.end();
            statusLabel(@src(), st.connection);
            if (st.connection != .idle) kit.gap(@src(), 12, 1);
            if (kit.button(@src(), .compact, "Comprobar", .{ .enabled = key.len > 0 and st.connection != .working }, .{ .gravity_y = 0.5 })) checkConnection();
        }
    }
    {
        const s = settingsSection(@src(), "Modelo y voz");
        defer s.end();
        {
            const model_id = prefs().str("elevenlabs.modelId", eleven.default_model);
            var detail: []const u8 = model_id;
            if (selectedModel()) |m| {
                detail = m.model_id;
                if (m.max_chars) |l| detail = kit.fmt("{s} · máx. {s} caracteres por petición", .{ detail, thousands(l) });
                detail = kit.fmt("{s} · {s}", .{ detail, if (m.spanish) "admite español" else "sin español" });
            }
            const r = settingsRow(@src(), "Modelo", detail);
            defer r.end();
            modelMenu(model_id);
            kit.gap(@src(), 8, 1);
            if (kit.button(@src(), .compact, "", .{ .icon = "rotate-cw", .enabled = key.len > 0 and !st.loading_lists }, .{ .gravity_y = 0.5 })) loadLists();
        }
        {
            const detail = if (selectedVoice()) |v| voiceTitle(v) else "Pégalo o elígelo de tus voces.";
            const r = settingsRow(@src(), "Voice ID", detail);
            defer r.end();
            if (settingsField(@src(), &st.voice_id, "ID de la voz", 220, T.font(15, .regular), false)) prefs().setStr("elevenlabs.voiceId", trimmed(&st.voice_id));
            kit.gap(@src(), 8, 1);
            voicesMenu();
        }
        if (st.loading_lists) {
            var r = kit.hstack(@src(), .{ .margin = .{ .h = 10 } });
            defer r.deinit();
            studioSpinner(@src());
            kit.gap(@src(), 8, 1);
            kit.text(@src(), "Cargando modelos y voces…", 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        } else if (st.list_error) |e| {
            var r = kit.hstack(@src(), .{ .margin = .{ .h = 10 } });
            defer r.deinit();
            labelWithIcon(@src(), "triangle-alert-fill", e, T.danger);
        }
    }
    {
        const s = settingsSection(@src(), "Probar");
        defer s.end();
        description(@src(), kit.fmt("Genera un audio corto con la voz y el modelo elegidos. Consume caracteres de tu cuenta ({d} en este texto).", .{text.charCount(st.sample.items)}));
        kit.gap(@src(), 1, 12);
        var te = kit.textArea(@src(), &st.sample, "", 14, 90, .{
            .corner_radius = Rect.all(8),
            .border = Rect.all(1),
            .color_border = T.field_border,
            .padding = Rect.all(8),
            .max_size_content = .height(90),
        });
        te.deinit();
        kit.gap(@src(), 1, 12);
        var r = kit.hstack(@src(), .{ .expand = .horizontal });
        defer r.deinit();
        const can = st.preview != .working and key.len > 0 and st.voice_id.items.len > 0 and trimmed(&st.sample).len > 0;
        if (generateButton(@src(), st.preview == .working, can)) generatePreview();
        playbackButtons();
        kit.gap(@src(), 10, 1);
        statusLabel(@src(), st.preview);
    }
    {
        const s = settingsSection(@src(), "Segmentos");
        defer s.end();
        {
            const r = settingsRow(@src(), "Caracteres por segmento", "Cada bloque del guion se divide en segmentos de este tamaño como máximo; cada segmento es una petición de audio. Más corto = más estable.");
            defer r.end();
            const size = writer.segmentSize(prefs());
            intStepper(@src(), thousands(size), "narration.segmentSize", 1000, 300, 5000, 100);
        }
        if (selectedModel()) |m| if (m.max_chars) |limit| if (writer.segmentSize(prefs()) > limit) {
            var r = kit.hstack(@src(), .{ .margin = .{ .y = 2, .h = 6 } });
            defer r.deinit();
            labelWithIcon(@src(), "triangle-alert-fill", kit.fmt("Es más que el máximo del modelo ({s}). Bájalo o algunos segmentos fallarán.", .{thousands(limit)}), T.layer);
        };
        {
            const r = settingsRow(@src(), "Etiquetas de audio", "Que la IA escriba marcas como [whispers] o [sighs] (Eleven v4 / v3).");
            defer r.end();
            toggle(@src(), "narration.audioTags", true);
        }
    }
}

fn modelMenu(model_id: []const u8) void {
    var t = menu.trigger(@src(), .{
        .background = true,
        .color_fill = T.content,
        .color_fill_hover = T.content,
        .color_fill_press = T.selected,
        .color_border = T.divider,
        .border = Rect.all(1),
        .corner_radius = Rect.all(9),
        // Derecha: 18 pt hasta las flechas, que llevan ~4 pt de margen propio dentro de su caja.
        .padding = .{ .x = 17, .w = 14 },
        .min_size_content = .{ .w = 10, .h = 38 },
        .gravity_y = 0.5,
    });
    defer t.deinit();
    {
        var r = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer r.deinit();
        kit.text(@src(), if (selectedModel()) |m| m.name else model_id, 15, .medium, T.text_primary, .{ .gravity_y = 0.5 });
        // SF "chevron.up.chevron.down" 11 semibold: 9×11 pt, a 8 pt del texto (la caja del icono suma ~4 pt).
        kit.gap(@src(), 5, 1);
        kit.icon(@src(), "chevrons-up-down", 16.5, T.text_primary, .{ .gravity_y = 0.5 });
    }
    const from = t.finish() orelse return;
    var fm = menu.open(@src(), from);
    defer fm.deinit();
    for (st.models, 0..) |m, i| {
        if (menu.item(@src(), m.name, .{ .id = i, .checked = std.mem.eql(u8, m.model_id, model_id) }) != null) {
            prefs().setStr("elevenlabs.modelId", m.model_id);
            fm.close();
        }
    }
    if (st.models.len == 0) {
        _ = menu.item(@src(), if (elevenKey().len == 0) "Añade la API key para ver los modelos" else "Sin modelos cargados", .{ .enabled = false });
    }
}

fn voicesMenu() void {
    var t = menu.trigger(@src(), .{
        .background = true,
        .color_fill = T.button,
        .color_fill_hover = T.hover,
        .color_fill_press = T.selected,
        .corner_radius = Rect.all(9),
        .padding = .{ .x = 12, .w = 12 },
        .min_size_content = .{ .w = 10, .h = 30 },
        .gravity_y = 0.5,
    });
    defer t.deinit();
    {
        var r = kit.hstack(@src(), .{ .gravity_y = 0.5 });
        defer r.deinit();
        kit.icon(@src(), "speech", 13, T.text_primary, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 6, 1);
        kit.text(@src(), "Mis voces", 13, .semibold, T.text_primary, .{ .gravity_y = 0.5 });
    }
    const from = t.finish() orelse return;
    var fm = menu.open(@src(), from);
    defer fm.deinit();
    for (st.voices, 0..) |v, i| {
        if (menu.item(@src(), voiceTitle(v), .{ .id = i }) != null) {
            setBuf(&st.voice_id, v.voice_id);
            prefs().setStr("elevenlabs.voiceId", v.voice_id);
            fm.close();
        }
    }
    if (st.voices.len == 0) _ = menu.item(@src(), "Sin voces cargadas", .{ .enabled = false });
}

/// "Generar y reproducir" (o "Generando…" con su indicador).
fn generateButton(src: Src, working: bool, enabled: bool) bool {
    if (working) {
        var b = kit.hstack(src, .{ .background = true, .color_fill = T.alpha(T.ink, 0.5), .corner_radius = Rect.all(9), .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 40 } });
        defer b.deinit();
        @import("studio.zig").spinnerColor(14, T.white);
        kit.gap(@src(), 8, 1);
        kit.text(@src(), "Generando…", 15, .semibold, T.white, .{ .gravity_y = 0.5 });
        return false;
    }
    return kit.button(src, .primary, "Generar y reproducir", .{ .icon = "play-fill", .enabled = enabled }, .{});
}

fn playbackButtons() void {
    if (st.audio_path == null) return;
    kit.gap(@src(), 10, 1);
    const playing = st.player.isPlaying();
    if (playing) dvui.refresh(null, @src(), null);
    if (kit.button(@src(), .secondary, if (playing) "Detener" else "Escuchar otra vez", .{ .icon = if (playing) "square-fill" else "rotate-ccw" }, .{})) {
        if (playing) st.player.stop() else replay();
    }
}

fn replay() void {
    const path = st.audio_path orelse return;
    st.player.open();
    st.player.play(&.{path}, &.{.{ .file = 0, .start = 0, .duration = st.audio_duration, .tail = true }}, st.audio_duration, 0);
}

// MARK: - Efectos

fn effectsPage() void {
    {
        const s = settingsSection(@src(), "Sonidos");
        defer s.end();
        {
            const r = settingsRow(@src(), "IA directora de sonido", "Diseña la capa de sonido completa (ambiente y todos los efectos, palabra a palabra). Usa la API key de ese proveedor (AI Provider).");
            defer r.end();
            const current = ai.Provider.fromString(prefs().str(layer.provider_key, "")) orelse .gemini;
            if (providerMenu(@src(), current, 1)) |p| prefs().setStr(layer.provider_key, @tagName(p));
        }
        {
            const r = settingsRow(@src(), "La IA decide las pausas", "Al dirigir el sonido, sustituye las pausas del guion por pausas naturales: solo donde hay una acción, nunca en momentos intensos.");
            defer r.end();
            toggle(@src(), layer.directs_pauses_key, true);
        }
        {
            const r = settingsRow(@src(), "Revisión, mezcla y prompts con IA", "Tras el director: un revisor corrige y completa, un mezclador ordena la mezcla para que no distraiga de la voz y un redactor pule cada prompt. Más llamadas, mejor resultado.");
            defer r.end();
            toggle(@src(), layer.review_key, true);
        }
        {
            const r = settingsRow(@src(), "Sonidos dentro del guion (antiguo)", "La IA del guion escribe @SONIDO. Ya no hace falta: la capa de sonido lo hace mejor.");
            defer r.end();
            toggle(@src(), "effects.scriptMarkers", false);
        }
        {
            const r = settingsRow(@src(), "Fidelidad al prompt", "Más alto: el sonido se ciñe más a la descripción y varía menos.");
            defer r.end();
            sliderControl(@src(), "effects.promptInfluence", 0.6, "{d:.0}%", 100);
        }
        {
            const r = settingsRow(@src(), "Volumen de los efectos", "Sobre la voz, al reproducir la línea de tiempo.");
            defer r.end();
            sliderControl(@src(), "effects.volume", 0.7, "{d:.0}%", 100);
        }
    }
    {
        const s = settingsSection(@src(), "Probar");
        defer s.end();
        description(@src(), "Describe la acción y cómo suena, en español. Usa la API key de ElevenLabs y consume créditos.");
        kit.gap(@src(), 1, 12);
        {
            var r = kit.hstack(@src(), .{ .expand = .horizontal });
            defer r.deinit();
            _ = settingsField(@src(), &st.fx_prompt, "Sonido", 280, T.font(15, .regular), false);
            kit.gap(@src(), 10, 1);
            var b: [32]u8 = undefined;
            _ = kit.stepperFont(@src(), text.formatSeconds(&b, st.fx_duration), T.font(13, .semibold), &st.fx_duration, script.EffectMarker.min, script.EffectMarker.max, 0.5, .{});
        }
        kit.gap(@src(), 1, 12);
        var r = kit.hstack(@src(), .{ .expand = .horizontal });
        defer r.deinit();
        const can = st.fx_status != .working and trimmed(&st.fx_prompt).len > 0;
        if (generateButton(@src(), st.fx_status == .working, can)) generateEffect();
        playbackButtons();
        kit.gap(@src(), 10, 1);
        statusLabel(@src(), st.fx_status);
    }
    {
        const s = settingsSection(@src(), "Espacial");
        defer s.end();
        const r = settingsRow(@src(), "Audio binaural", "Mejor con auriculares.");
        defer r.end();
        toggle(@src(), "effects.binaural", false);
    }
}

// MARK: - Export

const formats = [_][2][]const u8{
    .{ "text", "Texto (.txt)" },
    .{ "m4a", "Audio (.m4a)" },
    .{ "mp3", "Audio (.mp3)" },
};

fn exportPage() void {
    {
        const s = settingsSection(@src(), "Videos");
        defer s.end();
        const folder = center.exportFolder();
        {
            const r = settingsRow(@src(), "Carpeta de videos", folder orelse "Sin elegir: se preguntará al generar el primer video.");
            defer r.end();
            if (folder) |f| {
                if (kit.button(@src(), .secondary, "Abrir", .{ .icon = "folder" }, .{})) native.reveal(dvui.currentWindow().arena(), f);
                kit.gap(@src(), 8, 1);
            }
            if (kit.button(@src(), .secondary, if (folder == null) "Elegir…" else "Cambiar…", .{}, .{})) _ = center.chooseFolder();
        }
        {
            const r = settingsRow(@src(), "Qué se guarda", "Una carpeta con el título que la IA le dio al guion, con el video, el audio y la miniatura. Si ya existe, se añade un número.");
            defer r.end();
            dvui.labelNoFmt(@src(), "Título/", .{}, .{ .font = T.mono(14, false), .color_text = T.text_muted, .gravity_y = 0.5, .padding = .{}, .margin = .{} });
        }
    }
    {
        const s = settingsSection(@src(), "Formato");
        defer s.end();
        {
            const r = settingsRow(@src(), "Formato de archivo", null);
            defer r.end();
            const cur = prefs().str("export.format", "m4a");
            var title: []const u8 = formats[1][1];
            for (formats) |f| if (std.mem.eql(u8, f[0], cur)) {
                title = f[1];
            };
            var titles: [formats.len][]const u8 = undefined;
            for (formats, 0..) |f, i| titles[i] = f[1];
            if (menuPicker(@src(), title, &titles, 2)) |i| prefs().setStr("export.format", formats[i][0]);
        }
        {
            const r = settingsRow(@src(), "Incluir efectos", null);
            defer r.end();
            toggle(@src(), "export.includeEffects", true);
        }
    }
}

// MARK: - Trabajos en segundo plano

fn maybeLoadLists() void {
    const key = elevenKey();
    const loaded_for = st.lists_for orelse "\x00";
    if (std.mem.eql(u8, loaded_for, key)) return;
    // Espera un poco mientras se escribe la key antes de pedir las listas.
    const wait = st.key_edited_ms + 600 - std.time.milliTimestamp();
    if (wait > 0) {
        dvui.refresh(null, @src(), null);
        return;
    }
    loadLists();
}

fn loadLists() void {
    const key = elevenKey();
    if (st.lists_for) |old| gpa.free(old);
    st.lists_for = gpa.dupe(u8, key) catch null;
    if (key.len == 0) {
        replaceLists(null, &.{}, &.{});
        setListError(null);
        return;
    }
    st.loading_lists = true;
    jobs.spawn(listsWorker, .{gpa.dupe(u8, key) catch return});
}

fn replaceLists(arena: ?*std.heap.ArenaAllocator, models: []const eleven.Model, voices: []const eleven.Voice) void {
    if (st.lists_arena) |old| {
        old.deinit();
        gpa.destroy(old);
    }
    st.lists_arena = arena;
    st.models = models;
    st.voices = voices;
}

fn setListError(msg: ?[]const u8) void {
    if (st.list_error) |old| gpa.free(old);
    st.list_error = if (msg) |m| gpa.dupe(u8, m) catch null else null;
}

const Lists = struct {
    key: []u8,
    arena: *std.heap.ArenaAllocator,
    models: []const eleven.Model = &.{},
    voices: []const eleven.Voice = &.{},
    err: ?[]const u8 = null,
    taken: bool = false,

    pub fn apply(m: *Lists) void {
        const current = st.lists_for orelse return;
        if (!std.mem.eql(u8, current, m.key)) return;
        st.loading_lists = false;
        if (m.err) |e| {
            setListError(e);
            return;
        }
        setListError(null);
        replaceLists(m.arena, m.models, m.voices);
        m.taken = true;
    }

    pub fn deinit(m: *Lists) void {
        gpa.free(m.key);
        if (!m.taken) {
            m.arena.deinit();
            gpa.destroy(m.arena);
        }
    }
};

fn listsWorker(key: []u8) void {
    const arena = gpa.create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(gpa);
    const a = arena.allocator();
    var msg: Lists = .{ .key = key, .arena = arena };
    if (eleven.models(a, key)) |ms| {
        msg.models = ms;
        if (eleven.voices(a, key)) |vs| {
            msg.voices = vs;
        } else |_| msg.err = a.dupe(u8, eleven.errorMessage()) catch "Error";
    } else |_| msg.err = a.dupe(u8, eleven.errorMessage()) catch "Error";
    jobs.post(Lists, msg);
}

const Target = enum { connection, preview, effect };

fn statusFor(t: Target) *Status {
    return switch (t) {
        .connection => &st.connection,
        .preview => &st.preview,
        .effect => &st.fx_status,
    };
}

/// Resultado de una comprobación o de una prueba de audio.
const Done = struct {
    target: Target,
    ok: bool,
    message: []u8,
    /// Audio para reproducir (ruta y duración).
    path: ?[]u8 = null,
    duration: f64 = 0,

    pub fn apply(m: *Done) void {
        statusFor(m.target).set(if (m.ok) .{ .success = m.message } else .{ .failure = m.message });
        if (m.path) |p| {
            if (st.audio_path) |old| gpa.free(old);
            st.audio_path = p;
            m.path = null;
            st.audio_duration = m.duration;
            if (st.open) replay();
        }
    }

    pub fn deinit(m: *Done) void {
        gpa.free(m.message);
        if (m.path) |p| gpa.free(p);
    }
};

fn postDone(target: Target, ok: bool, message: []const u8) void {
    jobs.post(Done, .{ .target = target, .ok = ok, .message = gpa.dupe(u8, message) catch return });
}

fn checkConnection() void {
    st.connection.set(.working);
    jobs.spawn(checkWorker, .{gpa.dupe(u8, elevenKey()) catch return});
}

fn checkWorker(key: []u8) void {
    defer gpa.free(key);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (eleven.subscription(a, key)) |sub| {
        var b: std.ArrayList(u8) = .empty;
        b.appendSlice(a, "Conectado") catch {};
        if (sub.tier.len > 0) b.print(a, " · plan {s}", .{sub.tier}) catch {};
        if (sub.limit > 0) {
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            b.print(a, " · {s} / {s} caracteres usados", .{ text.thousands(&b1, @intCast(sub.used)), text.thousands(&b2, @intCast(sub.limit)) }) catch {};
        }
        postDone(.connection, true, b.items);
    } else |_| {
        // Las keys con permisos limitados no pueden leer la suscripción: probamos con los modelos.
        if (eleven.last_status == 401 or eleven.last_status == 403) {
            if (eleven.models(a, key)) |_| {
                postDone(.connection, true, "Conectado (la key no tiene permiso para ver la suscripción)");
            } else |_| postDone(.connection, false, eleven.errorMessage());
        } else postDone(.connection, false, eleven.errorMessage());
    }
}

const AudioJob = struct {
    target: Target,
    key: []u8,
    text: []u8,
    voice: []u8 = &.{},
    model: []u8 = &.{},
    duration: f64 = 0,
    influence: f64 = 0,
};

fn generatePreview() void {
    st.preview.set(.working);
    st.player.stop();
    jobs.spawn(audioWorker, .{AudioJob{
        .target = .preview,
        .key = gpa.dupe(u8, elevenKey()) catch return,
        .text = gpa.dupe(u8, trimmed(&st.sample)) catch return,
        .voice = gpa.dupe(u8, std.mem.trim(u8, st.voice_id.items, " ")) catch return,
        .model = gpa.dupe(u8, prefs().str("elevenlabs.modelId", eleven.default_model)) catch return,
    }});
}

fn generateEffect() void {
    st.fx_status.set(.working);
    st.player.stop();
    jobs.spawn(audioWorker, .{AudioJob{
        .target = .effect,
        .key = gpa.dupe(u8, elevenKey()) catch return,
        .text = gpa.dupe(u8, trimmed(&st.fx_prompt)) catch return,
        .duration = st.fx_duration,
        .influence = prefs().float("effects.promptInfluence", 0.6),
    }});
}

fn audioWorker(job: AudioJob) void {
    defer {
        gpa.free(job.key);
        gpa.free(job.text);
        gpa.free(job.voice);
        gpa.free(job.model);
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const data = switch (job.target) {
        .preview => eleven.synthesize(a, job.key, job.text, job.voice, job.model),
        else => eleven.soundEffect(a, job.key, job.text, job.duration, job.influence, false),
    } catch return postDone(job.target, false, eleven.errorMessage());
    const pcm = audio.decode(a, data) catch return postDone(job.target, false, "No se pudo leer el audio.");
    const name = if (job.target == .preview) "settings-preview.mp3" else "settings-effect.mp3";
    const path = store.path(gpa, name) catch return;
    store.writeFileAtomic(path, data) catch {
        gpa.free(path);
        return postDone(job.target, false, "No se pudo guardar el audio.");
    };
    jobs.post(Done, .{ .target = job.target, .ok = true, .message = gpa.dupe(u8, "Funciona ✓") catch return, .path = path, .duration = pcm.duration() });
}
