//! Intersect unions of field postings in their shared importance order.
const std = @import("std");
const io = @import("../infra/io.zig");
const bundle = @import("bundle.zig");
const format = @import("index_model.zig");
const index = @import("index.zig");
const model = @import("model.zig");
const postings = @import("index_postings.zig");
const edit = @import("query_edit.zig");
const parse = @import("query_parse.zig");
const rank = @import("query_rank.zig");
const zones = @import("zones.zig");
const Allocator = std.mem.Allocator;

pub const weights = struct {
    pub const name = 115;
    pub const street = 107;
    pub const city = 72;
    pub const region = 45;
    pub const street_type = 128;
    pub const house_number = 149;
    pub const postal = 150;
    pub const numeric_alternate = 95;
    pub const structured = 150;
    pub const transliteration = 10;
    pub const edit_cost = 40;
    pub const importance_cap = 8192;
    pub const importance_divisor = 128;
    pub const language = 12;
    /// For a name whose words were all asked for, and less for a longer one.
    /// What a word of the longer one has over the name of a city goes too.
    pub const whole_name = 48;
    /// Off for a word that goes on after what was typed.
    pub const unfinished = 12;
    pub const near = 160;
    pub const near_scale_m = 1500.0;
    pub const layers = [4]u16{ 18, 8, 0, 12 };
    pub const max_layer = 18;
};

pub fn fieldWeight(term: parse.Term, field: format.Field) ?u16 {
    if (term.field) |required| return if (required == field) weights.structured else null;
    return switch (field) {
        .name => weights.name,
        .street => if (term.kind == .street_type or term.kind == .direction) weights.street_type else weights.street,
        .city => weights.city,
        .region => weights.region,
        .postcode => switch (term.kind) {
            .postcode => weights.postal,
            .house_number => weights.numeric_alternate,
            else => null,
        },
        .house_number => switch (term.kind) {
            .house_number => weights.house_number,
            .postcode => weights.numeric_alternate,
            else => null,
        },
    };
}

pub fn record(data: bundle.Data, document: format.Document) *const model.Record {
    return switch (document.kind) {
        .place => &data.places[document.row].record,
        .street => &data.streets[document.row].record,
        .address => &data.addresses[document.row].record,
        .poi => &data.pois[document.row].record,
    };
}

pub const Hit = struct {
    id: format.RecordId,
    importance: u16,

    fn order(self: Hit) u64 {
        return @as(u64, std.math.maxInt(u16) - self.importance) << 32 | self.id;
    }
};

const Stream = struct {
    cursor: postings.Iterator,
    current: ?Hit = null,
    strength: u16,
    field: format.Field,

    fn step(self: *Stream, data: bundle.Data, counts: format.RecordCounts) !void {
        const id = try self.cursor.next() orelse {
            self.current = null;
            return;
        };
        const hit: Hit = .{ .id = id, .importance = record(data, counts.document(id).?).attr.importance };
        if (self.current) |prior| if (hit.order() <= prior.order()) return error.InvalidGeocodePostingOrder;
        self.current = hit;
    }

    fn advance(self: *Stream, target: u64, data: bundle.Data, counts: format.RecordCounts, deadline: io.Deadline) !void {
        while (self.current) |hit| {
            if (hit.order() >= target) return;
            const ordinal = self.cursor.ordinal;
            if (ordinal % postings.checkpoint_stride == 0) {
                if (deadline.expired()) return error.DeadlineExceeded;
                if (try self.jump(target, data, counts)) continue;
            }
            try self.step(data, counts);
        }
    }

    fn jump(self: *Stream, target: u64, data: bundle.Data, counts: format.RecordCounts) !bool {
        const stride = postings.checkpoint_stride;
        // Skip the current group when the following restart still precedes
        // the target. The binary search then avoids every intermediate group.
        var low = self.cursor.ordinal / stride + 1;
        var high = (self.cursor.list.count - 1) / stride + 1;
        if (low >= high) return false;
        var best = try self.probe(low * stride, data, counts);
        if (best.current.?.order() > target) return false;
        while (low + 1 < high) {
            const middle = low + (high - low) / 2;
            const tested = try self.probe(middle * stride, data, counts);
            if (tested.current.?.order() <= target) {
                best = tested;
                low = middle;
            } else high = middle;
        }
        self.* = best;
        return true;
    }

    fn probe(self: Stream, ordinal: u32, data: bundle.Data, counts: format.RecordCounts) !Stream {
        var probe_stream = self;
        try probe_stream.cursor.seek(ordinal);
        try probe_stream.step(data, counts);
        return probe_stream;
    }
};

pub const Clause = struct {
    streams: std.ArrayList(Stream) = .empty,
    size: u64 = 0,

    pub fn add(self: *Clause, a: Allocator, list: postings.List, strength: u16, field: format.Field) !void {
        // Alternate spellings can reach the same term. Keep its best score.
        for (self.streams.items) |*stream| {
            if (stream.cursor.list.bytes.ptr == list.bytes.ptr) {
                stream.strength = @max(stream.strength, strength);
                return;
            }
        }
        try self.append(a, list, strength, field);
    }

    fn append(self: *Clause, a: Allocator, list: postings.List, strength: u16, field: format.Field) !void {
        try self.streams.append(a, .{ .cursor = list.iterator(), .strength = strength, .field = field });
        self.size += list.count;
    }

    pub fn smaller(_: void, a: Clause, b: Clause) bool {
        return a.size < b.size;
    }
};

pub fn exact(
    a: Allocator,
    view: index.View,
    term: parse.Term,
    scratch: []u8,
    deadline: io.Deadline,
) !Clause {
    var clause: Clause = .{};
    try addExacts(a, &clause, view, term, scratch, deadline);
    return clause;
}

pub fn addExacts(a: Allocator, clause: *Clause, view: index.View, term: parse.Term, scratch: []u8, deadline: io.Deadline) !void {
    for (format.fields) |field| {
        const strength = fieldWeight(term, field) orelse continue;
        try addExact(a, clause, view, field, term.text, strength, scratch, deadline);
        if (term.latin.len != 0) try addExact(a, clause, view, field, term.latin, strength - weights.transliteration, scratch, deadline);
        if (term.kind == .postcode and term.field == null and field == .house_number) {
            const house_key = std.mem.trimStart(u8, term.text, "0");
            if (house_key.len < term.text.len)
                try addExact(a, clause, view, field, if (house_key.len == 0) "0" else house_key, strength, scratch, deadline);
        }
    }
}

pub fn addPrefix(
    a: Allocator,
    clause: *Clause,
    view: index.View,
    field: format.Field,
    text: []const u8,
    strength: u16,
    scratch: []u8,
    deadline: io.Deadline,
) !void {
    var cursor = try view.prefix(field, text, scratch, deadline);
    while (try cursor.next(deadline)) |term|
        try clause.append(a, term.list, if (term.text.len == text.len) strength else strength - weights.unfinished, field);
}

fn addExact(
    a: Allocator,
    clause: *Clause,
    view: index.View,
    field: format.Field,
    text: []const u8,
    strength: u16,
    scratch: []u8,
    deadline: io.Deadline,
) !void {
    var cursor = try view.prefix(field, text, scratch, deadline);
    if (try cursor.next(deadline)) |term| {
        if (std.mem.eql(u8, term.text, text)) try clause.add(a, term.list, strength, field);
    }
}

pub fn addEdits(
    a: Allocator,
    clause: *Clause,
    view: index.View,
    term: parse.Term,
    scratch: []u8,
    deadline: io.Deadline,
) !void {
    if (term.kind == .house_number or term.kind == .postcode or term.kind == .stop_word) return;
    if (term.field == .house_number or term.field == .postcode) return;
    for (format.fields) |field| {
        const strength = fieldWeight(term, field) orelse continue;
        var matcher = edit.Matcher.init(term.text) orelse return;
        var alias = if (term.latin.len == 0) null else edit.Matcher.init(term.latin);
        var cursor = try view.prefix(field, "", scratch, deadline);
        while (try cursor.next(deadline)) |word| {
            const direct = if (matcher.distance(word.text)) |distance| fuzzyScore(strength, distance, 0) else 0;
            const latin = if (alias) |*latin_matcher| match: {
                const distance = latin_matcher.distance(word.text) orelse break :match 0;
                break :match fuzzyScore(strength, distance, weights.transliteration);
            } else 0;
            if (@max(direct, latin) != 0) try clause.add(a, word.list, @max(direct, latin), field);
        }
    }
}

fn fuzzyScore(strength: u16, distance: u8, penalty: u16) u16 {
    if (distance == 0) return 0;
    return @max(1, strength -| (@as(u16, distance) * weights.edit_cost + penalty));
}

/// What the words of a query are to a place that has them all.
pub const Asked = struct {
    /// Words of its own name, and of the street that it is on.
    name: u32 = 0,
    street: u32 = 0,
    number: bool = false,
    /// More than its region.
    found: bool = false,

    /// See `rank.textScore`.
    pub fn mostForWholeName(self: Asked) u32 {
        return if (self.name + self.street == 0) 0 else weights.whole_name;
    }

    fn note(self: *Asked, field: format.Field) void {
        switch (field) {
            .name => self.name += 1,
            .street => self.street += 1,
            .house_number => self.number = true,
            .city, .postcode, .region => {},
        }
        if (field != .region) self.found = true;
    }
};

/// The places with any word of a clause, in the shared order. A beginning like
/// `sch` has thousands of words, so that only the next place of the first one
/// is looked at.
const Union = struct {
    streams: []Stream,
    /// The words with places left, as a heap by the next one.
    heap: []Head,
    /// The words from the weakest to the strongest. Those before `weakest` are
    /// left out, and those from `strongest` on have no places left.
    ranked: []u32,
    weakest: usize = 0,
    strongest: usize,
    /// The most that a word gives in the name of a place.
    in_name: u32,

    const Head = struct { order: u64, stream: u32 };

    /// The stream that gives a place its score comes last.
    fn weaker(streams: []const Stream, a: u32, b: u32) bool {
        if (streams[a].strength != streams[b].strength) return streams[a].strength < streams[b].strength;
        return a > b;
    }

    fn rebuild(self: *Union, heads: []Head) void {
        var count: usize = 0;
        for (self.ranked[self.weakest..]) |i| if (self.streams[i].current) |hit| {
            heads[count] = .{ .order = hit.order(), .stream = i };
            count += 1;
        };
        self.heap = heads[0..count];
        var i = count / 2;
        while (i != 0) {
            i -= 1;
            self.sift(i);
        }
    }

    fn sift(self: *Union, from: usize) void {
        if (from >= self.heap.len) return;
        const moved = self.heap[from];
        var at = from;
        while (2 * at + 1 < self.heap.len) {
            var child = 2 * at + 1;
            if (child + 1 < self.heap.len and self.heap[child + 1].order < self.heap[child].order) child += 1;
            if (moved.order <= self.heap[child].order) break;
            self.heap[at] = self.heap[child];
            at = child;
        }
        self.heap[at] = moved;
    }

    fn advance(self: *Union, target: u64, data: bundle.Data, counts: format.RecordCounts, deadline: io.Deadline) !?u64 {
        var steps: usize = 0;
        while (self.heap.len != 0 and self.heap[0].order < target) : (steps += 1) {
            if (steps % 1024 == 1023 and deadline.expired()) return error.DeadlineExceeded;
            const stream = &self.streams[self.heap[0].stream];
            try stream.advance(target, data, counts, deadline);
            if (stream.current) |hit| {
                self.heap[0].order = hit.order();
            } else {
                self.heap[0] = self.heap[self.heap.len - 1];
                self.heap.len -= 1;
            }
            self.sift(0);
        }
        return if (self.heap.len == 0) null else self.heap[0].order;
    }

    /// The strongest word of the place `target`, which is the next one.
    fn best(self: Union, target: u64) *const Stream {
        var found = self.heap[0].stream;
        // All heads with this place are at the top of the heap, each below
        // another one.
        var at: usize = 1;
        while (true) {
            if (at < self.heap.len and self.heap[at].order == target) {
                if (weaker(self.streams, found, self.heap[at].stream)) found = self.heap[at].stream;
                at = 2 * at + 1;
                continue;
            }
            while (at != 0 and at % 2 == 0) at = (at - 1) / 2;
            if (at == 0) return &self.streams[found];
            at += 1;
        }
    }

    /// The most that a word with places left gives.
    fn most(self: *Union) u32 {
        while (self.strongest > self.weakest) : (self.strongest -= 1) {
            const stream = self.streams[self.ranked[self.strongest - 1]];
            if (stream.current != null) return stream.strength;
        }
        return 0;
    }
};

/// Passes over places that can't be among the answers: the rest of a kind once
/// the answers so far are better than it can be, and what is too far away.
pub const Passing = struct {
    zones: *const zones.Zones,
    limit: zones.Limit,
    /// What every place gets beside the scores of its words, for its
    /// importance and for its kind.
    given: u32,
    /// No place with a smaller bonus is wanted now.
    least_bonus: u32 = 0,
};

/// The places that have a word of every clause. A region says more about a
/// place, but does not find one: everything is in it.
pub const Intersection = struct {
    a: Allocator,
    heads: []Union.Head,
    ranks: []u32,
    unions: []Union,
    data: bundle.Data,
    counts: format.RecordCounts,
    previous: ?Hit = null,
    checks: u8 = 0,
    /// What `leaveOut` was told last.
    floor: u32 = 0,
    rest: u32 = std.math.maxInt(u32),
    passing: ?Passing = null,

    pub fn start(a: Allocator, clauses: []const Clause, data: bundle.Data, counts: format.RecordCounts, deadline: io.Deadline) !Intersection {
        var total: usize = 0;
        for (clauses) |clause| total += clause.streams.items.len;
        const unions = try a.alloc(Union, clauses.len);
        errdefer a.free(unions);
        const heads = try a.alloc(Union.Head, total);
        errdefer a.free(heads);
        const ranks = try a.alloc(u32, total);
        errdefer a.free(ranks);
        var used: usize = 0;
        for (clauses, unions) |clause, *one| {
            const streams = clause.streams.items;
            const ranked = ranks[used..][0..streams.len];
            var count: usize = 0;
            var in_name: u32 = 0;
            for (streams, 0..) |*stream, i| {
                if (i % 64 == 0 and deadline.expired()) return error.DeadlineExceeded;
                stream.cursor = stream.cursor.list.iterator();
                stream.current = null;
                if (clauses.len == 1 and stream.field == .region) continue;
                try stream.step(data, counts);
                if (stream.field == .name) in_name = @max(in_name, stream.strength);
                ranked[count] = @intCast(i);
                count += 1;
            }
            std.mem.sortUnstable(u32, ranked[0..count], @as([]const Stream, streams), Union.weaker);
            one.* = .{ .streams = streams, .heap = &.{}, .ranked = ranked[0..count], .strongest = count, .in_name = in_name };
            one.rebuild(heads[used..][0..count]);
            used += streams.len;
        }
        return .{ .a = a, .heads = heads, .ranks = ranks, .unions = unions, .data = data, .counts = counts };
    }

    /// In this order an arena gets its memory back.
    pub fn deinit(self: *Intersection) void {
        self.a.free(self.ranks);
        self.a.free(self.heads);
        self.a.free(self.unions);
        self.* = undefined;
    }

    /// Every returned hit occurs in at least one field of each clause.
    pub fn next(self: *Intersection, deadline: io.Deadline) !?struct { hit: Hit, text_score: u32, asked: Asked } {
        if (self.unions.len == 0) return null;
        var target: u64 = if (self.previous) |prior| prior.order() + 1 else 0;
        while (true) {
            if (self.checks % 64 == 0 and deadline.expired()) return error.DeadlineExceeded;
            self.checks +%= 1;
            const before = target;
            // The clause with the fewest places decides where to look.
            target = try self.unions[0].advance(target, self.data, self.counts, deadline) orelse return null;
            if (self.passing) |*passing| {
                const first = target;
                target = try self.pass(passing, target, deadline);
                if (target != first) continue;
            }
            for (self.unions[1..]) |*one| target = try one.advance(target, self.data, self.counts, deadline) orelse return null;
            if (target != before) continue;
            const hit = self.unions[0].streams[self.unions[0].heap[0].stream].current.?;
            self.previous = hit;
            var score: u32 = 0;
            var asked: Asked = .{};
            for (self.unions) |one| {
                const own = one.best(target);
                score += own.strength;
                asked.note(own.field);
            }
            if (asked.found) return .{ .hit = hit, .text_score = score, .asked = asked };
            target += 1;
        }
    }

    /// The first place from `target` on that may be good and near enough. All
    /// places up to there have the same importance and kind.
    fn pass(self: *Intersection, passing: *Passing, target: u64, deadline: io.Deadline) !u64 {
        const id: format.RecordId = @truncate(target);
        const raw: u16 = @intCast(std.math.maxInt(u16) - (target >> 32));
        const kind = self.counts.document(id).?.kind;
        const most = passing.given + rank.importance(raw) + weights.layers[@backingInt(kind)] + self.mostText(kind);
        passing.limit.bonus = @max(passing.least_bonus, self.floor -| most);
        if (passing.limit.bonus == 0 and passing.limit.bounds == null) return target;
        return target - id + try passing.zones.next(&passing.limit, id, self.counts.end(kind), deadline);
    }

    /// The most that `rank.textScore` gives to a place of a kind.
    fn mostText(self: *Intersection, kind: format.Kind) u32 {
        var words: u32 = 0;
        // What is lost at least if one of the words has to be in its name.
        var lost: ?u32 = null;
        for (self.unions) |*one| {
            const most = one.most();
            words += most;
            if (one.in_name != 0) lost = @min(lost orelse most, most -| one.in_name);
        }
        const in_name = if (lost) |less| words - less + weights.whole_name else 0;
        const elsewhere = switch (kind) {
            .street => words + weights.whole_name,
            // One word is at most half of a street's name and a number.
            .address => words + @as(u32, if (self.unions.len == 1) weights.whole_name / 2 else weights.whole_name),
            .place, .poi => words,
        };
        return @max(in_name, elsewhere);
    }

    /// Leaves out words that no place with a score of `floor` has as its best
    /// one. A place gets at most `rest` beside the scores of its words and the
    /// bonus for its whole name.
    pub fn leaveOut(self: *Intersection, floor: u32, rest: u32) void {
        if (floor == self.floor and rest == self.rest) return;
        self.floor = floor;
        self.rest = rest;
        var total = rest;
        for (self.unions) |*one| total += one.most();
        var used: usize = 0;
        for (self.unions) |*one| {
            const heads = self.heads[used..];
            used += one.streams.len;
            const others = total - one.most();
            const first = one.weakest;
            while (one.weakest < one.ranked.len) : (one.weakest += 1) {
                const stream = one.streams[one.ranked[one.weakest]];
                const whole = self.unions.len != 1 or stream.field == .name or stream.field == .street;
                if (others + stream.strength + @as(u32, if (whole) weights.whole_name else 0) >= floor) break;
            }
            if (one.weakest == first) continue;
            one.rebuild(heads);
            total = others + one.most();
        }
    }
};

test "intersection jumps to sparse hits across importance-ordered restart groups" {
    const t = std.testing;
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var places: [512]model.Place = undefined;
    for (&places, 0..) |*place, i| {
        place.* = .{ .kind = .{}, .record = .{
            .osm_id = @intCast(i),
            .coordinate = .{ .lng = 0, .lat = 0 },
            .attr = .{ .source = .node, .importance = if (i % 2 == 1) 7 else 3 },
        } };
    }
    const data: bundle.Data = .{ .places = &places };
    const counts: format.RecordCounts = .{ .place = places.len };
    var all: std.ArrayList(u8) = .empty;
    var writer = try postings.Writer.init(a, &all, places.len);
    for (0..2) |pass| for (0..places.len / 2) |i| {
        try writer.append(@intCast(i * 2 + 1 - pass));
    };
    const expected = [_]format.RecordId{ 125, 491, 260, 500 };
    var sparse: std.ArrayList(u8) = .empty;
    var sparse_writer = try postings.Writer.init(a, &sparse, expected.len);
    for (expected) |id| try sparse_writer.append(id);
    var clauses: [2]Clause = @splat(.{});
    try clauses[0].add(a, try postings.List.init(try sparse_writer.finish(), expected.len), 10, .name);
    try clauses[1].add(a, try postings.List.init(try writer.finish(), places.len), 50, .city);
    var matches: Intersection = try .start(a, &clauses, data, counts, .none);
    for (expected) |id| {
        const match = (try matches.next(.none)).?;
        try t.expectEqual(id, match.hit.id);
        try t.expectEqual(60, match.text_score);
        try t.expectEqual(@as(Asked, .{ .name = 1, .found = true }), match.asked);
    }
    try t.expectEqual(null, try matches.next(.none));
}
