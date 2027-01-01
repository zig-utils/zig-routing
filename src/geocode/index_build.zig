//! Parallel analyzer runs with in-memory merging into an atomic index file.
const std = @import("std");
const io = @import("../infra/io.zig");
const bundle = @import("bundle.zig");
const model = @import("model.zig");
const format = @import("index_model.zig");
const analysis = @import("analyze.zig");
const postal = @import("postcode.zig");
const posting = @import("index_postings.zig");
const index_writer = @import("index_writer.zig");
const sort = @import("sort_runs.zig").sort;
const Allocator = std.mem.Allocator;

pub const Report = struct {
    terms: u64,
    postings: u64,
    analyzed_bytes: u64,
    index_bytes: u64,
    dictionary_bytes: u64,
    postings_bytes: u64,
    workers: usize,
};

pub fn counts(data: bundle.Data) !format.RecordCounts {
    const result: format.RecordCounts = .{
        .place = std.math.cast(u32, data.places.len) orelse return error.GeocodeIndexTooLarge,
        .street = std.math.cast(u32, data.streets.len) orelse return error.GeocodeIndexTooLarge,
        .address = std.math.cast(u32, data.addresses.len) orelse return error.GeocodeIndexTooLarge,
        .poi = std.math.cast(u32, data.pois.len) orelse return error.GeocodeIndexTooLarge,
    };
    if (result.total() > std.math.maxInt(u32)) return error.GeocodeIndexTooLarge;
    return result;
}

pub fn build(a: Allocator, path: []const u8, requested: usize, deadline: io.Deadline) !Report {
    const dir = try io.Directory.open(path);
    defer dir.close();
    var source = try bundle.Bundle.openInDir(dir, deadline);
    defer source.close();
    const records = try counts(source.data);
    const size: usize = @intCast(records.total());
    const preferred = if (requested != 0) requested else std.Thread.getCpuCount() catch 1;
    const worker_count = @max(1, @min(preferred, size));
    const workers = try a.alloc(Worker, worker_count);
    defer a.free(workers);
    var cancel = std.atomic.Value(bool).init(false);
    for (workers, 0..) |*worker, i| {
        worker.* = .{
            .owned = .init(std.heap.page_allocator),
            .data = source.data,
            .records = records,
            .first = @intCast(partition(size, i, worker_count)),
            .end = @intCast(partition(size, i + 1, worker_count)),
            .deadline = deadline,
            .cancel = &cancel,
        };
    }
    defer for (workers) |*worker| worker.owned.deinit();
    const threads = try a.alloc(std.Thread, worker_count - 1);
    defer a.free(threads);
    {
        var active: usize = 0;
        defer for (threads[0..active]) |thread| thread.join();
        errdefer cancel.store(true, .release);
        for (workers[1..], threads) |*worker, *thread| {
            if (deadline.expired()) return error.DeadlineExceeded;
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
            active += 1;
        }
        workers[0].run();
    }
    var analyzed: u64 = 0;
    for (workers) |worker| {
        if (worker.failure) |err| return err;
        analyzed = std.math.add(u64, analyzed, worker.analyzed) catch return error.GeocodeIndexTooLarge;
    }
    const staged = try dir.temporaryFile();
    defer staged.file.close();
    errdefer dir.deleteFile(&staged.name) catch {};
    var writer: index_writer.Writer = .{ .a = a, .file = staged.file, .uuid = source.uuid, .records = records, .deadline = deadline };
    defer writer.deinit();
    try merge(a, workers, &writer, deadline);
    const header = try writer.finish(analyzed);
    if (deadline.expired()) return error.DeadlineExceeded;
    try dir.replaceFile(&staged.name, format.filename);
    try dir.sync();
    return .{
        .terms = header.terms,
        .postings = header.postings,
        .analyzed_bytes = header.analyzed_bytes,
        .index_bytes = writer.offset,
        .dictionary_bytes = header.dictionary_bytes,
        .postings_bytes = header.postings_bytes,
        .workers = worker_count,
    };
}

fn partition(total: usize, worker: usize, count: usize) usize {
    return @intCast(@as(u64, total) * worker / count);
}

const Posting = struct {
    id: format.RecordId,
    importance: u16,

    fn less(_: void, a: Posting, b: Posting) bool {
        if (a.importance != b.importance) return a.importance > b.importance;
        return a.id < b.id;
    }
};

const Entry = struct {
    key: []const u8,
    items: std.ArrayList(Posting) = .empty,

    fn less(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

/// How the names of a record are read that do not say in which language they are.
const Locale = struct {
    country: analysis.Country = .unknown,
    languages: []const analysis.Language = &.{.und},
};

const Worker = struct {
    owned: std.heap.ArenaAllocator,
    data: bundle.Data,
    records: format.RecordCounts,
    first: format.RecordId,
    end: format.RecordId,
    deadline: io.Deadline,
    cancel: *std.atomic.Value(bool),
    scratch: analysis.Scratch = .{},
    lookup: std.StringHashMapUnmanaged(u32) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    key: std.ArrayList(u8) = .empty,
    analyzed: u64 = 0,
    failure: ?anyerror = null,

    fn run(self: *Worker) void {
        self.collect() catch |err| {
            self.failure = err;
            self.cancel.store(true, .release);
        };
    }

    fn collect(self: *Worker) !void {
        const a = self.owned.allocator();
        var id = self.first;
        while (id < self.end) : (id += 1) {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            if (self.cancel.load(.acquire)) return;
            try self.addDocument(a, self.records.document(id).?, id);
        }
        var entry_scratch: std.ArrayList(Entry) = .empty;
        try sort(Entry, a, self.entries.items, &entry_scratch, Entry.less, self.deadline);
        entry_scratch.deinit(a);
        var posting_scratch: std.ArrayList(Posting) = .empty;
        defer posting_scratch.deinit(a);
        for (self.entries.items) |entry| {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            if (self.cancel.load(.acquire)) return;
            try sort(Posting, a, entry.items.items, &posting_scratch, Posting.less, self.deadline);
        }
    }

    fn addDocument(self: *Worker, a: Allocator, document: format.Document, id: format.RecordId) !void {
        const row = document.row;
        const core = switch (document.kind) {
            .place => self.data.places[row].record,
            .street => self.data.streets[row].record,
            .address => self.data.addresses[row].record,
            .poi => self.data.pois[row].record,
        };
        const entry: Posting = .{ .id = id, .importance = core.attr.importance };
        const iso = try self.data.countryIso(core.hierarchy.country);
        const country = analysis.Country.fromIso(iso);
        const locale: Locale = .{ .country = country, .languages = analysis.Options.languages(country) };
        try self.addNames(a, .name, core.names, locale, entry);
        if (document.kind == .street) try self.addNames(a, .street, core.names, locale, entry);
        if (document.kind == .address) {
            const address = self.data.addresses[row];
            try self.addText(a, .name, try address.house_name.get(self.data.text), locale, entry);
            const street = try address.street.get(self.data.text);
            const place = try address.place.get(self.data.text);
            try self.addText(a, .street, if (street.len != 0) street else place, locale, entry);
            try self.addText(a, .city, place, locale, entry);
            try self.addText(a, .house_number, try address.number.get(self.data.text), .{}, entry);
        }
        for ([_]model.AdminId{ core.hierarchy.city, core.hierarchy.district }) |part| {
            if (try self.data.admin(part)) |region| try self.addNames(a, .city, region.names, locale, entry);
        }
        for ([_]model.AdminId{ core.hierarchy.county, core.hierarchy.state }) |part| {
            if (try self.data.admin(part)) |region| try self.addNames(a, .region, region.names, locale, entry);
        }
        try self.addPostcodes(a, try core.hierarchy.postcode.get(self.data.text), iso, locale, entry);
    }

    fn addNames(self: *Worker, a: Allocator, field: format.Field, names: model.Span, locale: Locale, entry: Posting) !void {
        for (try names.get(self.data.names)) |name| {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            const tag = try name.language.get(self.data.text);
            const own = [_]analysis.Language{.fromTag(tag)};
            try self.addText(a, field, try name.text.get(self.data.text), if (tag.len != 0) .{ .country = locale.country, .languages = &own } else locale, entry);
        }
    }

    /// A text is there in every language that it may be in. Most words are the
    /// same in all, and are listed once.
    fn addText(self: *Worker, a: Allocator, field: format.Field, text: []const u8, locale: Locale, entry: Posting) !void {
        if (text.len == 0) return;
        for (locale.languages) |language| {
            const parsed = try self.scratch.analyze(a, text, .{ .language = language, .country = locale.country, .whole_compounds = true }, self.deadline);
            self.analyzed = std.math.add(u64, self.analyzed, parsed.bytes.len) catch return error.GeocodeIndexTooLarge;
            for (parsed.tokens) |token| {
                if (self.deadline.expired()) return error.DeadlineExceeded;
                try self.addTerm(a, field, parsed.text(token), entry);
                try self.addTerm(a, field, parsed.latin(token), entry);
            }
        }
    }

    fn addPostcodes(self: *Worker, a: Allocator, text: []const u8, iso: []const u8, locale: Locale, entry: Posting) !void {
        if (text.len == 0) return;
        var parts = std.mem.splitScalar(u8, text, ';');
        while (parts.next()) |part| {
            if (self.deadline.expired()) return error.DeadlineExceeded;
            if (postal.Code.normalize(part, iso)) |code| {
                var lower: [32]u8 = undefined;
                const term = std.ascii.lowerString(&lower, code.bytes());
                self.analyzed = std.math.add(u64, self.analyzed, term.len) catch return error.GeocodeIndexTooLarge;
                try self.addTerm(a, .postcode, term, entry);
                // Few know the last four digits of a ZIP code.
                if (std.mem.eql(u8, iso, "US") and term.len == 10 and term[5] == '-') try self.addTerm(a, .postcode, term[0..5], entry);
            } else {
                try self.addText(a, .postcode, part, locale, entry);
            }
        }
    }

    fn addTerm(self: *Worker, a: Allocator, field: format.Field, term: []const u8, entry: Posting) !void {
        if (term.len == 0) return;
        if (term.len > format.max_term_bytes) return error.InvalidGeocodeTerm;
        self.key.clearRetainingCapacity();
        try self.key.append(a, @backingInt(field));
        try self.key.appendSlice(a, term);
        const present = try self.lookup.getOrPut(a, self.key.items);
        if (!present.found_existing) {
            const saved = try a.dupe(u8, self.key.items);
            present.key_ptr.* = saved;
            present.value_ptr.* = std.math.cast(u32, self.entries.items.len) orelse return error.GeocodeIndexTooLarge;
            try self.entries.append(a, .{ .key = saved });
        }
        const items = &self.entries.items[present.value_ptr.*].items;
        if (items.items.len == 0 or items.items[items.items.len - 1].id != entry.id)
            try items.append(a, entry);
    }
};

fn merge(a: Allocator, runs: []const Worker, writer: *index_writer.Writer, deadline: io.Deadline) !void {
    const cursors = try a.alloc(usize, runs.len);
    defer a.free(cursors);
    @memset(cursors, 0);
    const active = try a.alloc([]const Posting, runs.len);
    defer a.free(active);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    while (true) {
        if (deadline.expired()) return error.DeadlineExceeded;
        var lowest: ?[]const u8 = null;
        for (runs, cursors) |run, current| {
            if (current == run.entries.items.len) continue;
            const key = run.entries.items[current].key;
            if (lowest == null or std.mem.lessThan(u8, key, lowest.?)) lowest = key;
        }
        const key = lowest orelse break;
        var active_count: usize = 0;
        var count: u32 = 0;
        for (runs, cursors) |run, *current| {
            if (current.* == run.entries.items.len) continue;
            const entry = run.entries.items[current.*];
            if (!std.mem.eql(u8, key, entry.key)) continue;
            current.* += 1;
            active[active_count] = entry.items.items;
            active_count += 1;
            count = std.math.add(u32, count, @intCast(entry.items.items.len)) catch return error.GeocodeIndexTooLarge;
        }
        bytes.clearRetainingCapacity();
        var encoded = try posting.Writer.init(a, &bytes, count);
        try mergePostings(active[0..active_count], &encoded, deadline);
        const list = try posting.List.init(try encoded.finish(), count);
        try writer.add(@fromBackingInt(@intCast(key[0])), key[1..], list);
    }
}

fn mergePostings(runs: [][]const Posting, writer: *posting.Writer, deadline: io.Deadline) !void {
    var remaining = runs.len;
    while (remaining != 0) {
        if (deadline.expired()) return error.DeadlineExceeded;
        var best: usize = 0;
        for (runs[1..remaining], 1..) |run, i| {
            if (Posting.less({}, run[0], runs[best][0])) best = i;
        }
        try writer.append(runs[best][0].id);
        runs[best] = runs[best][1..];
        if (runs[best].len == 0) {
            remaining -= 1;
            runs[best] = runs[remaining];
        }
    }
}
