import sys
p='test/gurka/assemble.zig'; s=open(p).read()
a='''                const good = if (client.exchange(testing.allocator, .{ .path = "/route", .body = self.body, .number = 0 })) |response| response.status == 200 else |_| false;
'''
assert s.count(a)==1
s=s.replace(a,'''                const good = if (client.exchange(testing.allocator, .{ .path = "/route", .body = self.body, .number = 0 })) |response| said: {
                    if (response.status != 200) std.debug.print("BAD {d} {s}\\n", .{ response.status, response.body[0..@min(160, response.body.len)] });
                    break :said response.status == 200;
                } else |err| said: {
                    std.debug.print("BAD {t}\\n", .{err});
                    break :said false;
                };
''')
if sys.argv[1]=='patient':
    i=s.index('test "newer data takes over while requests'); b='.{ .address = .loopback(0), .threads = worker_count }'
    j=s.index(b,i); s=s[:j]+'.{ .address = .loopback(0), .threads = worker_count, .patience_ms = 600_000 }'+s[j+len(b):]
open(p,'w').write(s)
p='build.zig'; s=open(p).read()
a='.root_source_file = b.path("test/gurka/examples.zig"),'
i=s.index(a); j=s.index('}) });',i); s=s[:j]+'}), .filters = &.{"newer data takes over"} });'+s[j+len('}) });'):]
s=s.replace('    test_step.dependOn(&b.addRunArtifact(gurka_tests).step);','    test_step.dependOn(&b.addRunArtifact(gurka_tests).step);\n    b.step("flaky", "one test").dependOn(&b.addInstallArtifact(gurka_tests, .{ .dest_sub_path = "flaky" }).step);',1)
open(p,'w').write(s)
