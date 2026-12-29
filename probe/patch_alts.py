p='src/search/alternates.zig'; s=open(p).read()
def sub(a,b):
    global s
    assert s.count(a)==1,(s.count(a),a); s=s.replace(a,b)
sub('    // A way over a node of an earlier way that','''    const t_ways = clock.read();
    var t_guess: u64 = 0;
    var t_way: u64 = 0;
    var t_pre: u64 = 0;
    var t_over: u64 = 0;
    var t_post: u64 = 0;
    var joined: usize = 0;
    // A way over a node of an earlier way that''')
sub('    // The bounds leave out most turns','    const pio = @import("../infra/io.zig");\n    const clock = pio.Timer.start();\n    // The bounds leave out most turns')
sub('    var tried: usize = 0;\n','''    var tried: usize = 0;
    defer std.debug.print("ALT cost {d:.0} vias {d} looked {d} tried {d} joined {d} found {d} ways_us {d} way_us {d} guess_us {d} pre_us {d} over_us {d} post_us {d}\\n", .{ total, between.vias.list.len, looked, tried, joined, count, t_ways / 1000, t_way / 1000, t_guess / 1000, t_pre / 1000, t_over / 1000, t_post / 1000 });
''')
sub('        looked += 1;\n','        looked += 1;\n        const c0 = clock.read();\n        var guessing = true;\n        defer if (guessing) {\n            t_guess += clock.read() - c0;\n        };\n')
sub('        tried += 1;\n        if (!try locallyOptimal(engine, arena, kernel, chosen[0], guess, way.before, query.settings, timing, guide, control)) continue;\n','''        tried += 1;
        const c1 = clock.read();
        t_guess += c1 - c0;
        guessing = false;
        const fine = try locallyOptimal(engine, arena, kernel, chosen[0], guess, way.before, query.settings, timing, guide, control);
        const c2 = clock.read();
        t_pre += c2 - c1;
        if (!fine) continue;
''')
sub('        const candidate = try multi.single(','        joined += 1;\n        const c3 = clock.read();\n        t_over += c3 - c2;\n        defer t_post += clock.read() - c3;\n        const candidate = try multi.single(')
sub('        try seen.put(a, via.node, {});\n','        t_way += clock.read() - c0;\n        try seen.put(a, via.node, {});\n')
open(p,'w').write(s)
