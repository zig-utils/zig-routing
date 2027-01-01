"""Adds a table of the slowest keystrokes to the benchmark, and two switches."""
import re, sys
from pathlib import Path
p = Path('src/cli/bench_autocomplete.zig'); s = p.read_text()
mark = '    var shared: Shared = .{};\n    const workers'
assert s.count(mark) == 1
s = s.replace(mark, '    try slowest(a, &engine, workload.strokes.items);\n' + mark)
s += '''
const Timed = struct {
    ns: u64,
    stroke: Stroke,

    fn slower(_: void, x: Timed, y: Timed) bool {
        return x.ns > y.ns;
    }
};

fn slowest(a: Allocator, engine: *const autocomplete.Engine, strokes: []const Stroke) !void {
    for (0..VARIANTS) |variant| {
        SWITCH
        const all = try a.alloc(Timed, strokes.len);
        var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer memory.deinit();
        for (strokes, all) |stroke, *timed| {
            timed.* = .{ .ns = std.math.maxInt(u64), .stroke = stroke };
            for (0..4) |_| {
                _ = memory.reset(.retain_capacity);
                const start = io.monotonicNs();
                std.mem.doNotOptimizeAway(try engine.suggest(memory.allocator(), stroke.request, .none));
                timed.ns = @min(timed.ns, io.monotonicNs() - start);
            }
        }
        std.mem.sortUnstable(Timed, all, {}, Timed.slower);
        var sum: u64 = 0;
        for (all) |timed| sum += timed.ns;
        const n = all.len;
        std.debug.print("TIMES variant {d} strokes {d} mean {d} p50 {d} p90 {d} p99 {d} max {d} us\\n", .{ variant, n, sum / n / 1000, all[n / 2].ns / 1000, all[n / 10].ns / 1000, all[n / 100].ns / 1000, all[0].ns / 1000 });
        for (all[0..30]) |timed| std.debug.print("SLOW {d} {d} us near={} [{s}]\\n", .{ variant, timed.ns / 1000, timed.stroke.request.filters.near != null, timed.stroke.request.text });
    }
}
'''
q = Path('src/geocode/query.zig'); t = q.read_text()
if 'pub fn readings' in t:
    s = s.replace('VARIANTS', '4').replace('SWITCH', 'query.experiment = @intCast(variant);')
    t = t.replace('pub const Engine = struct {', 'pub var experiment: u8 = 0;\n\npub const Engine = struct {', 1)
    old = 'rank.maxBonus(filters) + retrieve.weights.whole_name;'
    assert t.count(old) == 1
    t = t.replace(old, 'rank.maxBonus(filters) + @as(u32, if (experiment & 1 == 0) retrieve.weights.whole_name else 0);')
    old = '        try all.append(a, options(language, iso));\n'
    assert t.count(old) == 1
    t = t.replace(old, old + '        if (experiment & 2 != 0) return all.items;\n')
    q.write_text(t)
else:
    s = s.replace('VARIANTS', '1').replace('SWITCH', '')
p.write_text(s)
