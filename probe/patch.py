import sys
def edit(p, old, new):
    s = open(p).read(); assert s.count(old) == 1, (p, s.count(old), old); open(p, 'w').write(s.replace(old, new))
if sys.argv[1] == 'count':
    edit('src/search/search.zig', '                    try control.check();\n                    return .{ .labels = labels.items, .index = top.label,', '                    try control.check();\n                    std.debug.print("SETTLED {d}\\n", .{settled});\n                    return .{ .labels = labels.items, .index = top.label,')
else:
    edit('src/accel/guide.zig', '                const estimator = self.estimator orelse return self.straight.estimateAt(node, cost);\n', '                if (cost >= -std.math.inf(f32)) return 0;\n                const estimator = self.estimator orelse return self.straight.estimateAt(node, cost);\n')
    edit('src/accel/guide.zig', '                const known = self.prices.get(@backingInt(edge)) orelse return self.estimateAt(node, cost);\n', '                if (cost >= -std.math.inf(f32)) return 0;\n                const known = self.prices.get(@backingInt(edge)) orelse return self.estimateAt(node, cost);\n')
