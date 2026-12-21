//! Línea de tiempo: todos los segmentos seguidos con su forma de onda, cabezal y controles. AudioTimeline.swift.
const std = @import("std");
const dvui = @import("dvui");
const T = @import("../ui/theme.zig");
const kit = @import("../ui/kit.zig");
const app = @import("../app.zig");
const model = @import("../core/model.zig");
const text = @import("../core/text.zig");
const studio = @import("../studio/studio.zig");

const Rect = dvui.Rect;
const Clip = studio.Clip;
const Physical = Rect.Physical;

const clip_height: f32 = 64;
const label_height: f32 = 13;

var scroll_info: dvui.ScrollInfo = .{ .vertical = .none, .horizontal = .auto };
/// Para seguir al cabezal / a la selección solo cuando cambian.
var last_follow: [64]u8 = undefined;
var last_follow_len: usize = 0;

fn pps() f32 {
    return @floatCast(app.state.prefs.float("timeline.pixelsPerSecond", 12));
}

fn width(c: Clip, p: f32) f32 {
    return @max(28, @as(f32, @floatCast(c.duration)) * p);
}

/// Posición x de un instante, siguiendo el ancho real de cada clip (los cortos tienen ancho mínimo).
fn position(time: f64, clips: []const Clip, p: f32) f32 {
    var x: f32 = 0;
    for (clips) |c| {
        const w = width(c, p);
        if (time < c.start + c.duration) {
            const f: f32 = if (c.duration > 0) @floatCast(@max(0, time - c.start) / c.duration) else 0;
            return x + w * f;
        }
        x += w + 2;
    }
    return x;
}

fn effectHeight(s: *model.Story) f32 {
    if (studio.st.mode == .voice) return 8;
    return if (s.soundLayer.len > 40) 12 else 16;
}

/// Reparte los efectos en filas para que no se tapen entre sí.
fn effectLanes(effects: []const Clip, p: f32, max_lanes: usize, a: std.mem.Allocator) []std.ArrayList(Clip) {
    var lanes: std.ArrayList(std.ArrayList(Clip)) = .empty;
    var ends: std.ArrayList(f64) = .empty;
    for (effects) |e| {
        const end = e.start + @max(e.duration, 18 / @max(@as(f64, p), 1));
        var placed = false;
        for (ends.items, 0..) |le, i| if (le <= e.start and i < max_lanes) {
            lanes.items[i].append(a, e) catch {};
            ends.items[i] = end;
            placed = true;
            break;
        };
        if (placed) continue;
        if (lanes.items.len < max_lanes) {
            var l: std.ArrayList(Clip) = .empty;
            l.append(a, e) catch {};
            lanes.append(a, l) catch {};
            ends.append(a, end) catch {};
        } else if (ends.items.len > 0) {
            var best: usize = 0;
            for (ends.items, 0..) |le, i| if (le < ends.items[best]) {
                best = i;
            };
            lanes.items[best].append(a, e) catch {};
            ends.items[best] = @max(ends.items[best], end);
        }
    }
    return lanes.items;
}

fn clipColor(c: Clip) dvui.Color {
    return switch (c.status) {
        .missing => T.danger,
        .outdated => T.warning,
        .ready, .generating => T.voice,
        .pause => if (c.seg.isQuestionPause()) T.question else T.pause,
    };
}

fn effectColor(c: Clip) dvui.Color {
    return switch (c.status) {
        .missing => T.danger,
        .outdated => T.warning,
        else => if (c.is_layer) T.layer else T.effect,
    };
}

/// Alto total de la línea de tiempo (para dejarle sitio debajo del editor).
pub fn height(s: *model.Story, l: studio.Layout) f32 {
    const a = kit.frameAlloc();
    const eh = effectHeight(s);
    const lanes = effectLanes(studio.audibleEffects(l, a), pps(), if (studio.st.mode == .voice) 3 else 4, a);
    const lanes_h: f32 = if (lanes.len == 0) 0 else @as(f32, @floatFromInt(lanes.len)) * (eh + 3) + 4;
    return 20 + 50 + (lanes_h + label_height + 4 + clip_height + 20) + 16;
}

pub fn view(s: *model.Story, l: studio.Layout) void {
    var outer = kit.vstack(@src(), .{ .expand = .horizontal, .padding = Rect.all(10) });
    defer outer.deinit();
    var card = kit.vstack(@src(), .{ .expand = .horizontal, .background = true, .color_fill = T.surface, .corner_radius = Rect.all(12) });
    defer card.deinit();
    transport(s, l);
    canvas(s, l);
    indicator();
}

// MARK: - Controles

fn transport(s: *model.Story, l: studio.Layout) void {
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 16, .y = 10, .w = 16 } });
    defer row.deinit();
    const playing = studio.st.player.isPlaying();
    const c = studio.counts(s, kit.frameAlloc());
    var any_take = false;
    for (l.clips) |x| if (x.take != null) {
        any_take = true;
    };
    const enabled = c.voice_ready > 0 or any_take;
    {
        const prev = dvui.alpha(if (enabled) 1 else 0.4);
        defer dvui.alphaSet(prev);
        var b = kit.pressable(@src(), .{ .min_size_content = .{ .w = 40, .h = 40 }, .max_size_content = .size(.{ .w = 40, .h = 40 }), .background = true, .color_fill = T.ink, .color_fill_hover = T.ink, .color_fill_press = T.alpha(T.ink, 0.8), .corner_radius = Rect.all(20), .gravity_y = 0.5 });
        kit.icon(@src(), if (playing) "pause-fill" else "play-fill", 15, T.white, .{ .gravity_x = 0.5, .gravity_y = 0.5 });
        kit.tooltip(@src(), b.data(), if (playing) "Pausar" else "Reproducir la línea de tiempo");
        if (b.clicked() and enabled) studio.togglePlayback(l.totalDuration());
        b.deinit();
    }
    kit.gap(@src(), 12, 1);
    if (kit.button(@src(), .compact, "", .{ .icon = "skip-back-fill" }, .{ .gravity_y = 0.5 })) {
        if (l.clips.len > 0) studio.jump(l.clips[0], 0, l.clips);
    }
    kit.gap(@src(), 12, 1);
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    kit.text(@src(), kit.fmt("{s} / {s}", .{ text.formatTime(&b1, studio.st.player.currentTime()), text.formatTime(&b2, l.totalDuration()) }), 13, .medium, T.text_primary, .{ .gravity_y = 0.5 });
    kit.spacer(@src());
    kit.gap(@src(), 8, 1);

    // Leyenda (si cabe).
    var items: std.ArrayList(struct { c: dvui.Color, t: []const u8 }) = .empty;
    const a = kit.frameAlloc();
    items.append(a, .{ .c = T.danger, .t = "Falta" }) catch {};
    items.append(a, .{ .c = T.warning, .t = "Texto cambiado" }) catch {};
    items.append(a, .{ .c = T.voice, .t = "Listo" }) catch {};
    if (studio.showsPauses()) items.append(a, .{ .c = T.pause, .t = "Pausa" }) catch {};
    if (studio.showsQuestionPauses()) items.append(a, .{ .c = T.question, .t = "Pregunta" }) catch {};
    if (studio.showsEffects() and c.effects_total > 0) items.append(a, .{ .c = T.effect, .t = "Sonido" }) catch {};
    if (studio.showsLayer() and s.soundLayer.len > 0) items.append(a, .{ .c = T.layer, .t = "Capa" }) catch {};
    var legend_w: f32 = 0;
    const f = T.font(12, .regular);
    for (items.items) |it| legend_w += 15 + f.textSize(it.t).w + 10;
    const avail = row.data().contentRect().w;
    if (avail > 0 and avail - 40 - 12 - 30 - 12 - 90 - 8 - 160 > legend_w) {
        for (items.items, 0..) |it, i| {
            var lr = kit.hstack(@src(), .{ .id_extra = i, .gravity_y = 0.5, .margin = .{ .w = 10 } });
            defer lr.deinit();
            var sq = kit.hstack(@src(), .{ .background = true, .color_fill = it.c, .corner_radius = Rect.all(2), .min_size_content = .{ .w = 10, .h = 10 }, .max_size_content = .size(.{ .w = 10, .h = 10 }), .gravity_y = 0.5 });
            sq.deinit();
            kit.gap(@src(), 5, 1);
            kit.text(@src(), it.t, 12, .regular, T.text_muted, .{ .gravity_y = 0.5 });
        }
    }
    kit.icon(@src(), "zoom-out", 13, T.text_muted, .{ .gravity_y = 0.5 });
    kit.gap(@src(), 6, 1);
    var value: f64 = pps();
    if (kit.slider(@src(), &value, 3, 40, 110, null, .{})) app.state.prefs.setFloat("timeline.pixelsPerSecond", value);
    kit.gap(@src(), 6, 1);
    kit.icon(@src(), "zoom-in", 13, T.text_muted, .{ .gravity_y = 0.5 });
}

// MARK: - Lienzo

fn canvas(s: *model.Story, l: studio.Layout) void {
    const a = kit.frameAlloc();
    const p = pps();
    const eh = effectHeight(s);
    const lanes = effectLanes(studio.audibleEffects(l, a), p, if (studio.st.mode == .voice) 3 else 4, a);
    const lanes_h: f32 = if (lanes.len == 0) 0 else @as(f32, @floatFromInt(lanes.len)) * (eh + 3) + 4;
    var total_w: f32 = 0;
    for (l.clips) |c| total_w += width(c, p) + 2;
    const content_h = lanes_h + label_height + 4 + clip_height;

    followIfNeeded(l, p);

    var sa = dvui.scrollArea(@src(), .{ .scroll_info = &scroll_info, .horizontal_bar = .hide, .vertical_bar = .hide }, .{ .expand = .horizontal, .background = false, .min_size_content = .{ .w = 10, .h = content_h + 20 } });
    defer sa.deinit();
    var box = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = total_w + 32, .h = content_h + 20 }, .padding = .{}, .margin = .{} });
    defer box.deinit();
    const rs = box.data().contentRectScale();
    const sc = rs.s;
    const ox = rs.r.x + 16 * sc;
    const oy = rs.r.y + 10 * sc;
    const visible = dvui.clipGet();

    // Clic: selecciona y mueve el cabezal.
    for (dvui.events()) |*e| {
        if (e.evt != .mouse) continue;
        const m = e.evt.mouse;
        if (m.action != .press or !m.button.pointer() or !visible.contains(m.p) or !rs.r.contains(m.p)) continue;
        e.handle(@src(), box.data());
        const lx = (m.p.x - ox) / sc;
        const ly = (m.p.y - oy) / sc;
        if (ly < lanes_h) {
            const lane: usize = @intFromFloat(@max(0, ly / (eh + 3)));
            if (lane < lanes.len) for (lanes[lane].items) |ef| {
                const x0 = position(ef.start, l.clips, p);
                const x1 = @max(x0 + 18, position(ef.start + ef.duration, l.clips, p));
                if (lx >= x0 and lx <= x1) {
                    studio.jump(ef, 0, l.clips);
                    break;
                }
            };
        } else {
            var x: f32 = 0;
            for (l.clips) |c| {
                const w = width(c, p);
                if (lx >= x and lx < x + w) {
                    studio.jump(c, @floatCast((lx - x) / @max(w, 1)), l.clips);
                    break;
                }
                x += w + 2;
            }
        }
    }

    // Carriles de efectos.
    for (lanes, 0..) |lane, li| for (lane.items) |ef| {
        const x0 = position(ef.start, l.clips, p);
        const x1 = position(ef.start + ef.duration, l.clips, p);
        const r: Physical = .{ .x = ox + x0 * sc, .y = oy + @as(f32, @floatFromInt(li)) * (eh + 3) * sc, .w = @max(18, x1 - x0) * sc, .h = eh * sc };
        if (r.x > visible.x + visible.w or r.x + r.w < visible.x) continue;
        drawEffect(ef, r, sc, eh, studio.isSelected(ef.id(a)));
    };

    // Clips de voz y pausas.
    var x: f32 = 0;
    for (l.clips) |c| {
        const w = width(c, p);
        defer x += w + 2;
        const cx = ox + x * sc;
        if (cx > visible.x + visible.w or cx + w * sc < visible.x) continue;
        const color = clipColor(c);
        if (c.seg.index == 1 and c.part == 0) {
            drawText(kit.fmt("{d} · {s}", .{ c.block_index, c.block_title }), T.font(11, .semibold), T.text_muted, .{ .x = cx, .y = oy + lanes_h * sc, .w = w * sc, .h = label_height * sc }, sc);
        }
        const r: Physical = .{ .x = cx, .y = oy + (lanes_h + label_height + 4) * sc, .w = w * sc, .h = clip_height * sc };
        const radius: Physical = .all(7 * sc);
        r.fill(radius, .{ .color = T.alpha(color, if (c.take == null) 0.10 else 0.16), .fade = 1 });
        if (c.status == .pause) {
            pauseFill(r, color, sc);
        } else {
            const pk = c.peaks();
            if (pk.len > 0) waveform(pk, .{ .x = r.x + 2 * sc, .y = r.y + 8 * sc, .w = r.w - 4 * sc, .h = r.h - 16 * sc }, color, sc);
        }
        const lbl = if (c.status == .missing) kit.fmt("{s} · Falta", .{c.label(a)}) else c.label(a);
        drawText(lbl, T.font(10, .bold), color, .{ .x = r.x + 4 * sc, .y = r.y + 4 * sc, .w = r.w - 8 * sc, .h = 14 * sc }, sc);
        const sel = studio.isSelected(c.seg.id);
        border(r, 7 * sc, if (sel) T.text_primary else T.alpha(color, 0.6), (if (sel) @as(f32, 2) else 1) * sc, c.take == null, 4 * sc, 3 * sc);
    }

    // Cabezal.
    const hx = ox + position(studio.st.player.currentTime(), l.clips, p) * sc;
    const head: Physical = .{ .x = hx, .y = oy, .w = 2 * sc, .h = (clip_height + 22 + lanes_h) * sc };
    head.fill(.{}, .{ .color = T.text_primary, .fade = 0 });
    if (studio.st.player.isPlaying()) dvui.refresh(null, @src(), null);
}

/// Al reproducir, sigue al segmento que suena; si no, centra el elegido cuando cambia.
fn followIfNeeded(l: studio.Layout, p: f32) void {
    const a = kit.frameAlloc();
    const playing = studio.st.player.isPlaying();
    const id: ?[]const u8 = if (playing) studio.currentSegmentId(l) else studio.st.selected;
    const key = id orelse return;
    if (key.len <= last_follow.len and last_follow_len == key.len and std.mem.eql(u8, last_follow[0..last_follow_len], key)) return;
    const n = @min(key.len, last_follow.len);
    @memcpy(last_follow[0..n], key[0..n]);
    last_follow_len = n;
    var x: f32 = 0;
    for (l.clips) |c| {
        const w = width(c, p);
        if (std.mem.eql(u8, c.seg.id, key) or std.mem.eql(u8, c.id(a), key)) {
            const view_w = scroll_info.viewport.w;
            const target = if (playing) x else x + 16 + w / 2 - view_w / 2;
            scroll_info.viewport.x = std.math.clamp(target, 0, scroll_info.scrollMax(.horizontal));
            return;
        }
        x += w + 2;
    }
}

/// Indicador de desplazamiento fino (SubtleScrollIndicator).
fn indicator() void {
    var row = kit.hstack(@src(), .{ .expand = .horizontal, .padding = .{ .x = 16, .w = 16, .h = 6 }, .min_size_content = .{ .w = 10, .h = 10 } });
    defer row.deinit();
    const rs = row.data().contentRectScale();
    const vw = scroll_info.viewport.w;
    const cw = scroll_info.virtual_size.w;
    if (cw <= vw + 1) return;
    const track = rs.r.w;
    const thumb = @max(36 * rs.s, track * vw / @max(cw, 1));
    const max_off = scroll_info.scrollMax(.horizontal);
    const x = if (max_off > 0) scroll_info.viewport.x / max_off * (track - thumb) else 0;
    const id = row.data().id;
    const dragging = dvui.dataGet(null, id, "drag", f32);
    const hovering = rs.r.contains(dvui.currentWindow().mouse_pt);
    const h: f32 = (if (hovering or dragging != null) @as(f32, 5) else 3) * rs.s;
    const r: Physical = .{ .x = rs.r.x + std.math.clamp(x, 0, track - thumb), .y = rs.r.y + (rs.r.h - h) / 2, .w = thumb, .h = h };
    r.fill(.all(h / 2), .{ .color = T.alpha(T.text_muted, if (hovering or dragging != null) 0.45 else 0.22), .fade = 1 });
    for (dvui.events()) |*e| {
        if (e.evt != .mouse) continue;
        const m = e.evt.mouse;
        if (m.action == .press and m.button.pointer() and rs.r.contains(m.p)) {
            e.handle(@src(), row.data());
            dvui.captureMouse(row.data(), e.num);
            dvui.dataSet(null, id, "drag", m.p.x);
        } else if (m.action == .motion and dragging != null) {
            const ratio = max_off / @max(track - thumb, 1);
            scroll_info.viewport.x = std.math.clamp(scroll_info.viewport.x + (m.p.x - dragging.?) * ratio, 0, max_off);
            dvui.dataSet(null, id, "drag", m.p.x);
            dvui.refresh(null, @src(), null);
        } else if (m.action == .release and dragging != null) {
            dvui.captureMouse(null, e.num);
            dvui.dataRemove(null, id, "drag");
        }
    }
}

// MARK: - Dibujo

fn drawEffect(c: Clip, r: Physical, sc: f32, eh: f32, selected: bool) void {
    const color = effectColor(c);
    const radius: Physical = .all(5 * sc);
    r.fill(radius, .{ .color = T.alpha(color, if (c.take == null) 0.10 else 0.18), .fade = 1 });
    if (c.take) |t| if (t.peaks.len > 0) waveform(t.peaks, .{ .x = r.x, .y = r.y + 3 * sc, .w = r.w, .h = r.h - 6 * sc }, T.alpha(color, 0.5), sc);
    if (eh >= 10 and c.status != .generating) {
        const f = T.font(if (eh < 18) 9 else 10, .semibold);
        const prev = dvui.clip(r);
        defer dvui.clipSet(prev);
        const icon_w: f32 = 8 * sc;
        drawText(c.title orelse c.seg.text, f, color, .{ .x = r.x + 5 * sc + icon_w + 3 * sc, .y = r.y + (r.h - f.textSize("M").h * sc) / 2, .w = r.w - 10 * sc - icon_w, .h = r.h }, sc);
        // Icono: bucle (ambiente) o altavoz.
        kit.drawIcon(if (c.loops) "repeat" else "volume-2", .{ .x = r.x + 4 * sc, .y = r.y + r.h / 2 - icon_w / 2, .w = icon_w, .h = icon_w }, sc, color);
    }
    border(r, 5 * sc, if (selected) T.text_primary else T.alpha(color, 0.6), (if (selected) @as(f32, 2) else 1) * sc, c.take == null, 3 * sc, 2 * sc);
}

/// Barras de la forma de onda, remuestreadas al ancho disponible.
fn waveform(peaks: []const f32, r: Physical, color: dvui.Color, sc: f32) void {
    if (r.w <= 0 or r.h <= 0) return;
    const bar_w = 2 * sc;
    const step = 3 * sc;
    const bars: usize = @max(1, @as(usize, @intFromFloat(r.w / step)));
    const visible = dvui.clipGet();
    const mid = r.y + r.h / 2;
    for (0..bars) |b| {
        const bx = r.x + @as(f32, @floatFromInt(b)) * step;
        if (bx + bar_w < visible.x or bx > visible.x + visible.w) continue;
        const from = b * peaks.len / bars;
        const to = @max(from + 1, (b + 1) * peaks.len / bars);
        var peak: f32 = 0;
        for (peaks[from..@min(to, peaks.len)]) |v| peak = @max(peak, v);
        const h = @max(1.5 * sc, peak * r.h);
        const br: Physical = .{ .x = bx, .y = mid - h / 2, .w = bar_w, .h = h };
        br.fill(.all(1 * sc), .{ .color = color, .fade = 0 });
    }
}

/// Relleno rayado para las pausas: se ve que ahí no hay voz.
fn pauseFill(r: Physical, color: dvui.Color, sc: f32) void {
    const prev = dvui.clip(r);
    defer dvui.clipSet(prev);
    var x = r.x - r.h;
    while (x < r.x + r.w) : (x += 8 * sc) {
        dvui.Path.stroke(.{ .points = &.{ .{ .x = x, .y = r.y + r.h }, .{ .x = x + r.h, .y = r.y } } }, .{ .thickness = 1 * sc, .color = T.alpha(color, 0.25) });
    }
}

/// Borde redondeado; discontinuo (sin audio) con trazos `dash` y huecos `gap_len`.
fn border(r: Physical, radius: f32, color: dvui.Color, thickness: f32, dashed: bool, dash: f32, gap_len: f32) void {
    const inset = r.insetAll(thickness / 2);
    if (!dashed) {
        inset.stroke(.all(radius), .{ .thickness = thickness, .color = color, .closed = true });
        return;
    }
    const edges = [_][2]dvui.Point.Physical{
        .{ .{ .x = inset.x + radius, .y = inset.y }, .{ .x = inset.x + inset.w - radius, .y = inset.y } },
        .{ .{ .x = inset.x + inset.w, .y = inset.y + radius }, .{ .x = inset.x + inset.w, .y = inset.y + inset.h - radius } },
        .{ .{ .x = inset.x + inset.w - radius, .y = inset.y + inset.h }, .{ .x = inset.x + radius, .y = inset.y + inset.h } },
        .{ .{ .x = inset.x, .y = inset.y + inset.h - radius }, .{ .x = inset.x, .y = inset.y + radius } },
    };
    for (edges) |e| {
        const dx = e[1].x - e[0].x;
        const dy = e[1].y - e[0].y;
        const len = @sqrt(dx * dx + dy * dy);
        if (len <= 0) continue;
        var t: f32 = 0;
        while (t < len) : (t += dash + gap_len) {
            const t2 = @min(len, t + dash);
            dvui.Path.stroke(.{ .points = &.{ .{ .x = e[0].x + dx * t / len, .y = e[0].y + dy * t / len }, .{ .x = e[0].x + dx * t2 / len, .y = e[0].y + dy * t2 / len } } }, .{ .thickness = thickness, .color = color });
        }
    }
}

/// Texto en una línea, cortado con "…" si no cabe.
fn drawText(str: []const u8, f: dvui.Font, color: dvui.Color, r: Physical, sc: f32) void {
    if (r.w <= 4) return;
    const max_w = r.w / sc;
    var s = str;
    if (f.textSize(s).w > max_w) {
        var end = s.len;
        while (end > 0) {
            end -= 1;
            while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
            const cand = kit.fmt("{s}…", .{s[0..end]});
            if (f.textSize(cand).w <= max_w) {
                s = cand;
                break;
            }
        }
        if (end == 0) return;
    }
    const prev = dvui.clip(r);
    defer dvui.clipSet(prev);
    dvui.renderText(.{ .font = f, .text = s, .rs = .{ .r = r, .s = sc }, .color = color }) catch {};
}

