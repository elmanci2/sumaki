//! Instantánea independiente de la biblioteca para renderizar aunque se cambie de proyecto.
const std = @import("std");
const model = @import("../core/model.zig");
const store = @import("../core/store.zig");
const studio = @import("../studio/studio.zig");
const app = @import("../app.zig");
const audio = @import("../audio.zig");
const eleven = @import("../services/elevenlabs.zig");
const rules = @import("mix_rules.zig");

pub const Input = struct {
    files: []const []const u8,
    sources: []const audio.Source,
    duration: f64,

    /// Usar un arena propiedad del trabajo: no conserva punteros al guion.
    pub fn snapshot(a: std.mem.Allocator, story: *model.Story) !Input {
        const layout = studio.layout(story, a);
        var files: std.ArrayList([]const u8) = .empty;
        var sources: std.ArrayList(audio.Source) = .empty;
        for (layout.clips) |clip| {
            if (clip.seg.kind == .pause) continue;
            const take = clip.take orelse continue;
            try sources.append(a, .{ .file = try fileIndex(a, &files, take.*), .start = clip.start, .source_start = clip.source_start, .duration = clip.duration });
        }
        const master = eleven.EffectSettings.current(&app.state.prefs).volume;
        for (studio.audibleEffects(layout, a)) |clip| {
            const take = clip.take orelse continue;
            try sources.append(a, .{
                .file = try fileIndex(a, &files, take.*),
                .start = clip.start,
                .duration = clip.duration,
                .volume = rules.effectVolume(clip.volume, master, clip.loops),
                .loops = clip.loops,
                .tail = !clip.loops,
            });
        }
        return .{ .files = try files.toOwnedSlice(a), .sources = try sources.toOwnedSlice(a), .duration = layout.totalDuration() };
    }
};

fn fileIndex(a: std.mem.Allocator, files: *std.ArrayList([]const u8), take: model.Take) !usize {
    const path = try store.audioPath(a, take);
    for (files.items, 0..) |existing, i| if (std.mem.eql(u8, existing, path)) return i;
    try files.append(a, path);
    return files.items.len - 1;
}
