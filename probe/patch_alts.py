p='src/search/alternates.zig'; s=open(p).read()
def sub(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
sub('    for (0..2 * query.count) |_| {\n        try control.check();\n','''    const pio = @import("../infra/io.zig");
    var t_search: u64 = 0;
    var t_check: u64 = 0;
    var tries: u32 = 0;
    var viables: u32 = 0;
    pieces = 0;
    defer std.debug.print("ALT cost {d:.0} tries {d} viable {d} pieces {d} found {d} search_us {d} check_us {d}\\n", .{ total, tries, viables, pieces, count, t_search / 1000, t_check / 1000 });
    for (0..2 * query.count) |_| {
        tries += 1;
        try control.check();
''')
sub('        const candidate = multi.guidedRoute(','        const t0 = pio.Timer.start();\n        defer t_check += t0.read();\n        const candidate = multi.guidedRoute(')
sub('        const priced = try price(a, view, kernel, candidate, timing, control);\n','        t_search += t0.read();\n        t_check -%= t0.read();\n        const priced = try price(a, view, kernel, candidate, timing, control);\n')
sub('sharing, control)) continue;\n        if (!try locally','sharing, control)) continue;\n        viables += 1;\n        if (!try locally')
sub('            const point = arena.mark();\n','            pieces += 1;\n            const point = arena.mark();\n')
sub('const Position = std','threadlocal var pieces: u32 = 0;\nconst Position = std')
open(p,'w').write(s)
