//! Modal "Generar nuevo": tema, resumen (comienzo/problema/resolución) y temática.
//! Al pulsar Generar envía todo a la IA configurada en Ajustes y crea el guion. GenerateModal.swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const modals = @import("modals.zig");
const model = @import("../core/model.zig");
const script = @import("../core/script.zig");
const ai = @import("../services/ai.zig");
const writer = @import("../services/writer.zig");
const jobs = @import("../jobs.zig");

const Rect = dvui.Rect;
const gpa = std.heap.c_allocator;

/// Temáticas predefinidas (RoleplayGenre.swift).
const presets = [_][]const u8{ "Yandere", "Novia", "Amor", "Tsundere", "Kuudere", "Amigos de la infancia", "Consuelo", "Para dormir" };

const Running = struct {
    token: *jobs.Token,
    started_ms: i64,
};

const State = struct {
    open: bool = false,
    theme: std.ArrayList(u8) = .empty,
    beginning: std.ArrayList(u8) = .empty,
    problem: std.ArrayList(u8) = .empty,
    resolution: std.ArrayList(u8) = .empty,
    custom_genre: std.ArrayList(u8) = .empty,
    genre: ?usize = null,
    uses_custom: bool = false,
    focus_theme: bool = false,
    running: ?Running = null,
    error_message: ?[]u8 = null,
};

var st: State = .{};

fn trimmed(b: *const std.ArrayList(u8)) []const u8 {
    return std.mem.trim(u8, b.items, " \t\r\n");
}

/// Al abrir, el formulario empieza vacío (como el `@State` del original).
fn load() void {
    st.open = true;
    for ([_]*std.ArrayList(u8){ &st.theme, &st.beginning, &st.problem, &st.resolution, &st.custom_genre }) |b| b.clearRetainingCapacity();
    st.genre = null;
    st.uses_custom = false;
    st.focus_theme = true;
    setError(null);
}

/// Se llama cada cuadro en el que el modal no está abierto: al cerrarlo se descarta lo que se esté generando.
pub fn closed() void {
    if (!st.open) return;
    st.open = false;
    stop();
}

fn setError(msg: ?[]const u8) void {
    if (st.error_message) |old| gpa.free(old);
    st.error_message = if (msg) |m| gpa.dupe(u8, m) catch null else null;
}

fn selectedGenre() []const u8 {
    if (st.uses_custom) return trimmed(&st.custom_genre);
    return if (st.genre) |i| presets[i] else "";
}

fn canGenerate() bool {
    return st.running == null and trimmed(&st.theme).len > 0 and selectedGenre().len > 0;
}

fn close() void {
    app.state.modal = .none;
}

// MARK: - Vista

pub fn modal() void {
    if (!st.open) load();
    var o = modals.Overlay.begin(@src(), 640, 820);
    const win = dvui.windowRect();
    const h = @min(820, win.h - 44 - 32);
    {
        var col = kit.vstack(@src(), .{ .expand = .both, .min_size_content = .{ .w = 10, .h = h } });
        defer col.deinit();
        if (modals.header(@src(), "Generar nuevo")) close();
        // Lo que queda para el formulario: sin cabecera (62), pie (1 + 72) ni aviso de error.
        form(@max(h - 62 - 73 - (if (st.error_message != null) banner_h else 0), 100));
        if (st.error_message) |e| errorBanner(e);
        footer();
    }
    if (o.end()) close();
    // ⌘↩ genera.
    for (dvui.events()) |*e| {
        if (e.handled or e.evt != .key) continue;
        const k = e.evt.key;
        if (k.action == .down and k.code == .enter and k.mod.command()) {
            e.handled = true;
            generate();
        }
    }
}

/// Alto del aviso de error en el cuadro anterior.
var banner_h: f32 = 0;

fn form(max_h: f32) void {
    var scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .max_size_content = .height(max_h) });
    defer scroll.deinit();
    var v = kit.vstack(@src(), .{ .expand = .horizontal, .padding = Rect.all(24) });
    defer v.deinit();
    const prev = dvui.alpha(if (st.running != null) 0.5 else 1);
    defer dvui.alphaSet(prev);

    {
        stepHeader(1, "Tema principal", "¿De qué trata el roleplay?");
        kit.gap(@src(), 1, 16);
        var f = kit.vstack(@src(), .{ .expand = .horizontal });
        defer f.deinit();
        kit.text(@src(), "Tema", 13, .semibold, T.text_primary, .{});
        kit.gap(@src(), 1, 8);
        var te = kit.textField(@src(), &st.theme, "Ej. Una noche de tormenta en la cabaña", 15, .{});
        if (st.focus_theme) {
            // El modal (ventana flotante) también tiene que tener el foco.
            dvui.focusSubwindow(dvui.subwindowCurrentId(), null);
            dvui.focusWidget(te.data().id, null, null);
            st.focus_theme = false;
        }
        te.deinit();
    }
    kit.gap(@src(), 1, 28);
    {
        stepHeader(2, "Resumen rápido", "Opcional. Ayuda a dar forma a la historia.");
        kit.gap(@src(), 1, 16);
        kit.labeledField(@src(), "Comienzo", &st.beginning, "Cómo empieza", true);
        kit.gap(@src(), 1, 16);
        kit.labeledField(@src(), "Problema", &st.problem, "Qué conflicto aparece", true);
        kit.gap(@src(), 1, 16);
        kit.labeledField(@src(), "Resolución", &st.resolution, "Cómo termina", true);
    }
    kit.gap(@src(), 1, 28);
    {
        stepHeader(3, "Temática", "El tipo de roleplay.");
        kit.gap(@src(), 1, 16);
        {
            var flow = dvui.flexbox(@src(), .{ .justify_content = .start }, .{ .expand = .horizontal, .margin = .{ .h = -8 } });
            defer flow.deinit();
            for (presets, 0..) |g, i| {
                if (genreChip(g, null, !st.uses_custom and st.genre == i, i)) {
                    st.uses_custom = false;
                    st.genre = i;
                }
            }
            if (genreChip("Otra…", "plus", st.uses_custom, presets.len)) st.uses_custom = true;
        }
        if (st.uses_custom) {
            kit.gap(@src(), 1, 16);
            kit.labeledField(@src(), "Tu temática", &st.custom_genre, "Escribe la temática", false);
        }
    }
}

fn stepHeader(number: usize, title: []const u8, detail: []const u8) void {
    var row = kit.hstack(@src(), .{ .id_extra = number, .expand = .horizontal });
    defer row.deinit();
    {
        var badge = kit.hstack(@src(), .{ .min_size_content = .{ .w = 28, .h = 28 }, .max_size_content = .size(.{ .w = 28, .h = 28 }), .background = true, .color_fill = T.ink, .corner_radius = Rect.all(7), .gravity_y = 0.5 });
        defer badge.deinit();
        kit.text(@src(), kit.fmt("{d}", .{number}), 14, .bold, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
    }
    kit.gap(@src(), 12, 1);
    var v = kit.vstack(@src(), .{ .gravity_y = 0.5 });
    defer v.deinit();
    kit.text(@src(), title, 18, .bold, T.text_primary, .{});
    kit.gap(@src(), 1, 2);
    kit.text(@src(), detail, 14, .regular, T.text_muted, .{});
}

fn genreChip(title: []const u8, icon_name: ?[]const u8, selected: bool, id: usize) bool {
    var b = kit.pressable(@src(), .{
        .id_extra = id,
        .min_size_content = .{ .w = 10, .h = 34 },
        .padding = .{ .x = 14, .w = 14 },
        .margin = .{ .w = 8, .h = 8 },
        .corner_radius = Rect.all(8),
        .background = true,
        .color_fill = if (selected) T.active_fill else T.button,
        .color_fill_hover = if (selected) T.active_fill else T.selected,
        .color_fill_press = if (selected) T.active_fill else T.selected,
    });
    defer b.deinit();
    var row = kit.hstack(@src(), .{ .gravity_y = 0.5 });
    defer row.deinit();
    const color = if (selected) T.active_text else T.text_primary;
    if (icon_name) |ic| {
        kit.icon(@src(), ic, 12, color, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 6, 1);
    }
    kit.text(@src(), title, 14, .medium, color, .{ .gravity_y = 0.5 });
    return b.clicked() and st.running == null;
}

fn errorBanner(msg: []const u8) void {
    var b = kit.hstack(@src(), .{ .expand = .horizontal, .background = true, .color_fill = T.alpha(T.danger, 0.08), .padding = .{ .x = 22, .y = 10, .w = 22, .h = 10 } });
    defer b.deinit();
    if (dvui.minSizeGet(b.data().id)) |ms| {
        if (@abs(ms.h - banner_h) > 0.5) dvui.refresh(null, @src(), null);
        banner_h = ms.h;
    }
    kit.icon(@src(), "triangle-alert-fill", 14, T.danger, .{ .gravity_y = 0 });
    kit.gap(@src(), 6, 1);
    kit.paragraph(@src(), msg, 14, .regular, T.danger, .{});
}

fn footer() void {
    kit.divider(@src(), .{ .color_fill = T.divider });
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 22, .y = 16, .w = 22, .h = 16 } });
    defer row.deinit();
    const prefs = &app.state.prefs;
    const settings = ai.Settings.current(kit.frameAlloc(), prefs) catch return;
    const plan = writer.plan(prefs);
    kit.icon(@src(), "cpu", 13, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 6, 1);
    kit.text(@src(), kit.fmt("{s} · {s} · ~{d} min, {d} bloques", .{ settings.provider.title(), settings.model, plan.minutes, plan.blockCount() }), 13, .regular, T.text_muted, .{ .gravity_y = 0.5 });
    kit.spacer(@src());
    kit.gap(@src(), 8, 1);
    if (kit.button(@src(), .text, if (st.running != null) "Detener" else "Cancelar", .{}, .{ .gravity_y = 0.5 })) {
        if (st.running != null) stop() else close();
    }
    kit.gap(@src(), 8, 1);
    if (st.running) |r| {
        // "Generando guion…" con el tiempo transcurrido.
        var b = kit.hstack(@src(), .{ .background = true, .color_fill = T.ink, .corner_radius = Rect.all(9), .padding = .{ .x = 20, .w = 20 }, .min_size_content = .{ .w = 10, .h = 40 }, .gravity_y = 0.5 });
        defer b.deinit();
        @import("studio.zig").spinnerColor(14, T.white);
        kit.gap(@src(), 8, 1);
        kit.text(@src(), "Generando guion…", 15, .semibold, T.white, .{ .gravity_y = 0.5 });
        kit.gap(@src(), 8, 1);
        const secs: u64 = @intCast(@max(@divTrunc(std.time.milliTimestamp() - r.started_ms, 1000), 0));
        kit.text(@src(), kit.fmt("{d}:{d:0>2}", .{ secs / 60, secs % 60 }), 15, .semibold, T.white, .{ .gravity_y = 0.5 });
    } else if (kit.button(@src(), .primary, "Generar", .{ .icon = "sparkles", .enabled = canGenerate() }, .{ .gravity_y = 0.5 })) {
        generate();
    }
}

// MARK: - Generación

const Job = struct {
    arena: *std.heap.ArenaAllocator,
    token: *jobs.Token,
    project_id: []const u8,
    settings: ai.Settings,
    system: []const u8,
    prompt: []const u8,
    brief: writer.Brief,
};

fn generate() void {
    if (!canGenerate()) return;
    const project = app.state.selectedProject() orelse return;
    const arena = gpa.create(std.heap.ArenaAllocator) catch return;
    arena.* = .init(gpa);
    const a = arena.allocator();
    const prefs = &app.state.prefs;
    const brief: writer.Brief = .{
        .theme = a.dupe(u8, trimmed(&st.theme)) catch return,
        .beginning = a.dupe(u8, trimmed(&st.beginning)) catch return,
        .problem = a.dupe(u8, trimmed(&st.problem)) catch return,
        .resolution = a.dupe(u8, trimmed(&st.resolution)) catch return,
        .genre = a.dupe(u8, selectedGenre()) catch return,
    };
    const settings = ai.Settings.current(a, prefs) catch return;
    const system = writer.systemPrompt(a, writer.currentTemplate(prefs), writer.plan(prefs), writer.Options.current(prefs)) catch return;
    const prompt = writer.userPrompt(a, brief) catch return;
    const token = jobs.Token.create();
    _ = token.retain();
    st.running = .{ .token = token, .started_ms = std.time.milliTimestamp() };
    setError(null);
    jobs.spawn(worker, .{Job{
        .arena = arena,
        .token = token,
        .project_id = a.dupe(u8, project.id) catch return,
        .settings = settings,
        .system = system,
        .prompt = prompt,
        .brief = brief,
    }});
}

fn stop() void {
    const r = st.running orelse return;
    r.token.cancel();
    r.token.release();
    st.running = null;
}

fn worker(job: Job) void {
    const a = job.arena.allocator();
    var done: Done = .{ .job = job };
    if (ai.complete(a, job.settings, job.system, job.prompt)) |result| {
        done.text = result.text;
        done.truncated = result.truncated;
    } else |_| {
        done.err = a.dupe(u8, ai.errorMessage()) catch "Error";
    }
    jobs.post(Done, done);
}

const Done = struct {
    job: Job,
    text: []const u8 = "",
    truncated: bool = false,
    err: ?[]const u8 = null,

    pub fn apply(d: *Done) void {
        // Detenido o cerrado: se descarta.
        if (d.job.token.isCancelled()) return;
        const r = st.running orelse return;
        if (r.token != d.job.token) return;
        r.token.release();
        st.running = null;
        if (d.err) |e| {
            setError(e);
            return;
        }
        createStory(d) catch setError("No se pudo guardar el guion.");
    }

    pub fn deinit(d: *Done) void {
        d.job.token.release();
        d.job.arena.deinit();
        gpa.destroy(d.job.arena);
    }
};

/// Un solo guion por proyecto: el nuevo reemplaza al anterior (y a sus versiones).
fn createStory(d: *Done) !void {
    const s = &app.state;
    const al = s.alloc();
    const prefs = &s.prefs;
    const project = s.library().findProject(d.job.project_id) orelse return;
    const doc = try script.Parser.parse(al, d.text, writer.segmentSize(prefs));
    const b = d.job.brief;
    const story: model.Story = .{
        .id = try model.newUUID(al),
        .theme = try al.dupe(u8, b.theme),
        .beginning = try al.dupe(u8, b.beginning),
        .problem = try al.dupe(u8, b.problem),
        .resolution = try al.dupe(u8, b.resolution),
        .genre = try al.dupe(u8, b.genre),
        .createdAt = model.now(),
        .script = try al.dupe(u8, d.text),
        .document = doc,
        .wasTruncated = d.truncated or !doc.isComplete,
        .providerName = try al.dupe(u8, d.job.settings.provider.title()),
        .model = try al.dupe(u8, d.job.settings.model),
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (project.stories) |*old| app.deleteStoryFiles(arena.allocator(), old);
    const list = try al.alloc(model.Story, 1);
    list[0] = story;
    project.stories = list;
    project.updatedAt = model.now();
    s.setLanguage("");
    s.changed();
    close();
}
