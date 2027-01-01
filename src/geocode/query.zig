//! Forward geocoding over a checked bundle and term index.
const std = @import("std");
const io = @import("../infra/io.zig");
const analysis = @import("analyze.zig");
const bundle = @import("bundle.zig");
const index = @import("index.zig");
const index_build = @import("index_build.zig");
const format = @import("index_model.zig");
const model = @import("model.zig");
const parse = @import("query_parse.zig");
const rank = @import("query_rank.zig");
const retrieve = @import("query_retrieve.zig");
const Zones = @import("zones.zig").Zones;
const Allocator = std.mem.Allocator;

pub const Bounds = rank.Bounds;
pub const Filters = rank.Filters;
pub const Pull = rank.Pull;
pub const Layer = format.Kind;
pub const Result = rank.Result;
pub const Text = parse.Text;
pub const Structured = parse.Structured;
pub const max_input_bytes = parse.max_input_bytes;
pub const max_results = 100;
pub const describe = rank.describe;

/// On the whole range of a u16.
pub fn importanceOf(data: bundle.Data, document: format.Document) u16 {
    return retrieve.record(data, document).attr.importance;
}

pub const Request = struct {
    text: Text,
    filters: Filters = .{},
    limit: usize = 10,
    typos: bool = true,
};

const Region = struct {
    id: model.AdminId,
    iso: []const u8,
};

const CountryAlias = struct {
    region: Region,
    terms: []const parse.Term,
};

pub const Scope = struct {
    country: model.AdminId = .unknown,
    country_score: u32 = 0,
};

const Hypothesis = struct {
    terms: []const parse.Term,
    scope: Scope = .{},
};

pub const Engine = struct {
    bundle: bundle.Bundle,
    index: index.Index,
    /// How texts are read in its countries, as far as that is known.
    locales: []const analysis.Options,
    memory: std.heap.ArenaAllocator,
    regions: []const Region,
    aliases: []const CountryAlias,
    zones: Zones = .{},

    pub fn open(a: Allocator, path: []const u8, deadline: io.Deadline) !Engine {
        const dir = try io.Directory.open(path);
        defer dir.close();
        var source = try bundle.Bundle.openInDir(dir, deadline);
        errdefer source.close();
        var dictionary = try index.Index.open(dir, source.uuid, deadline);
        errdefer dictionary.close();
        if (!std.meta.eql(dictionary.view.header.records, try index_build.counts(source.data)))
            return error.GeocodeIndexRecordCountMismatch;

        var memory: std.heap.ArenaAllocator = .init(a);
        errdefer memory.deinit();
        const owned = memory.allocator();
        var regions: std.ArrayList(Region) = .empty;
        var aliases: std.ArrayList(CountryAlias) = .empty;
        {
            var scratch: analysis.Scratch = .{};
            defer scratch.deinit(owned);
            for (source.data.admins, 0..) |admin, i| {
                if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
                if (admin.attr.division != .country) continue;
                const id: model.AdminId = @fromBackingInt(@intCast(i + 1));
                const region: Region = .{ .id = id, .iso = try source.data.countryIso(id) };
                try regions.append(owned, region);
                for (try admin.names.get(source.data.names)) |label| {
                    const text = try label.text.get(source.data.text);
                    const terms = parse.parse(owned, .{ .free = text }, .{}, "", &scratch, deadline) catch |err| switch (err) {
                        error.TooManyGeocodeTokens => continue,
                        else => return err,
                    };
                    if (terms.len != 0) try aliases.append(owned, .{ .region = region, .terms = terms });
                }
            }
        }
        var locales: std.ArrayList(analysis.Options) = .empty;
        for (regions.items) |region| {
            if (analysis.Country.fromIso(region.iso) != .unknown) try addLocales(owned, &locales, region.iso);
        }
        const zones: Zones = try .init(owned, source.data, dictionary.view.header.records, deadline);
        return .{
            .bundle = source,
            .index = dictionary,
            .locales = locales.items,
            .memory = memory,
            .regions = regions.items,
            .aliases = aliases.items,
            .zones = zones,
        };
    }

    pub fn close(self: *Engine) void {
        self.memory.deinit();
        self.index.close();
        self.bundle.close();
        self.* = undefined;
    }

    /// Allocations and formatted display strings live in the request arena.
    /// The other result strings borrow the opened bundle.
    pub fn search(self: *const Engine, arena: Allocator, request: Request, deadline: io.Deadline) ![]Result {
        try validate(request.filters, request.limit, deadline);
        try parse.checkText(request.text);
        if (request.filters.layers.count() == 0) return &.{};
        var analyzer: analysis.Scratch = .{};
        defer analyzer.deinit(arena);
        const hypotheses = try self.interpret(arena, request, &analyzer, deadline);
        if (hypotheses.len == 0) return &.{};

        const scratch = try arena.alloc(u8, self.index.view.scratchBytes());
        var top: rank.Top = .{ .entries = try arena.alloc(rank.Ranked, request.limit) };
        const prepared = try arena.alloc([]retrieve.Clause, hypotheses.len);
        for (hypotheses, prepared) |hypothesis, *clauses| {
            clauses.* = try arena.alloc(retrieve.Clause, hypothesis.terms.len);
            for (hypothesis.terms, clauses.*) |term, *clause|
                clause.* = try retrieve.exact(arena, self.index.view, term, scratch, deadline);
            try self.collect(arena, hypothesis.scope, clauses.*, request.filters, &top, deadline);
        }
        if (top.len == 0 and request.text == .free) {
            for (hypotheses, prepared) |hypothesis, clauses|
                try self.collectJoined(arena, hypothesis, clauses, false, scratch, request.filters, &top, deadline);
        }
        if (top.len == 0 and request.typos) {
            for (hypotheses, prepared) |hypothesis, clauses| {
                var had_exact: [parse.max_tokens]bool = undefined;
                var all_found = true;
                for (hypothesis.terms, clauses, 0..) |term, *clause, i| {
                    had_exact[i] = clause.streams.items.len != 0;
                    if (!had_exact[i]) {
                        all_found = false;
                        try retrieve.addEdits(arena, clause, self.index.view, term, scratch, deadline);
                    }
                }
                if (!all_found) try self.collect(arena, hypothesis.scope, clauses, request.filters, &top, deadline);
                if (top.len != 0) continue;
                for (hypothesis.terms, clauses, had_exact[0..clauses.len]) |term, *clause, had|
                    if (had) try retrieve.addEdits(arena, clause, self.index.view, term, scratch, deadline);
                try self.collect(arena, hypothesis.scope, clauses, request.filters, &top, deadline);
            }
        }
        if (top.len == 0 and request.typos and request.text == .free) {
            for (hypotheses, prepared) |hypothesis, clauses|
                try self.collectJoined(arena, hypothesis, clauses, true, scratch, request.filters, &top, deadline);
        }
        if (top.len == 0 and request.text == .free) {
            for (hypotheses, prepared) |hypothesis, clauses|
                try self.collectWithout(arena, hypothesis, clauses, request.filters, &top, deadline);
        }
        return rank.assembleAll(arena, self.bundle.data, top, request.filters.language, deadline);
    }

    /// Oude Gracht may be written as one word here. `clauses` are those of the
    /// words on their own.
    fn collectJoined(self: *const Engine, a: Allocator, hypothesis: Hypothesis, clauses: []const retrieve.Clause, mistyped: bool, scratch: []u8, filters: Filters, top: *rank.Top, deadline: io.Deadline) !void {
        const terms = hypothesis.terms;
        if (terms.len < 2) return;
        const some = try a.alloc(retrieve.Clause, terms.len - 1);
        for (terms[0 .. terms.len - 1], terms[1..], 0..) |first, second, i| {
            if (isNumber(first) or isNumber(second)) continue;
            const joined: parse.Term = .{
                .text = try std.mem.concat(a, u8, &.{ first.text, second.text }),
                .latin = if (first.latin.len + second.latin.len == 0) "" else try std.mem.concat(a, u8, &.{
                    if (first.latin.len == 0) first.text else first.latin,
                    if (second.latin.len == 0) second.text else second.latin,
                }),
            };
            var clause: retrieve.Clause = .{};
            if (mistyped)
                try retrieve.addEdits(a, &clause, self.index.view, joined, scratch, deadline)
            else
                try retrieve.addExacts(a, &clause, self.index.view, joined, scratch, deadline);
            if (clause.streams.items.len == 0) continue;
            @memcpy(some[0..i], clauses[0..i]);
            some[i] = clause;
            @memcpy(some[i + 1 ..], clauses[i + 2 ..]);
            try self.collect(a, hypothesis.scope, some, filters, top, deadline);
        }
    }

    /// Nothing has all words, so one or two of them may be wrong or unknown
    /// here: the house number, the postcode, a quarter. Most have to be right.
    fn collectWithout(self: *const Engine, a: Allocator, hypothesis: Hypothesis, all: []const retrieve.Clause, filters: Filters, top: *rank.Top, deadline: io.Deadline) !void {
        var known: std.ArrayList(retrieve.Clause) = .empty;
        var names: usize = 0;
        for (all, hypothesis.terms) |clause, term| if (clause.streams.items.len != 0) {
            // The names go first, see below.
            if (isNumber(term)) try known.append(a, clause) else {
                try known.insert(a, names, clause);
                names += 1;
            }
        };
        const count = known.items.len;
        const left_out = all.len - count;
        const some = try a.alloc(retrieve.Clause, count);
        if (left_out != 0 and enough(names, count, all.len)) {
            @memcpy(some, known.items);
            try self.collect(a, hypothesis.scope, some, filters, top, deadline);
            if (top.len != 0) return;
        }
        if (count < 2) return;
        for (0..count) |i| {
            if (!enough(names - @intFromBool(i < names), count - 1, all.len)) continue;
            try self.collect(a, hypothesis.scope, without(some, known.items, i, i), filters, top, deadline);
        }
        if (top.len != 0) return;
        for (0..count) |i| for (i + 1..count) |j| {
            if (!enough(names - @intFromBool(i < names) - @intFromBool(j < names), count - 2, all.len)) continue;
            try self.collect(a, hypothesis.scope, without(some, known.items, i, j), filters, top, deadline);
        };
    }

    fn without(out: []retrieve.Clause, all: []const retrieve.Clause, i: usize, j: usize) []retrieve.Clause {
        var count: usize = 0;
        for (all, 0..) |clause, k| {
            if (k == i or k == j) continue;
            out[count] = clause;
            count += 1;
        }
        return out[0..count];
    }

    /// `names` of the `left` words are no numbers.
    fn enough(names: usize, left: usize, all: usize) bool {
        return names != 0 and 2 * left > all;
    }

    fn isNumber(term: parse.Term) bool {
        return term.kind == .house_number or term.kind == .postcode;
    }

    /// The most important records that the filters let through.
    pub fn list(self: *const Engine, arena: Allocator, filters: Filters, limit: usize, deadline: io.Deadline) ![]Result {
        try validate(filters, limit, deadline);
        var top: rank.Top = .{ .entries = try arena.alloc(rank.Ranked, limit) };
        try self.collectAll(.{}, filters, &top, deadline);
        return rank.assembleAll(arena, self.bundle.data, top, filters.language, deadline);
    }

    pub fn defaultIso(self: *const Engine) []const u8 {
        return if (self.regions.len == 1) self.regions[0].iso else "";
    }

    /// How a text may be read: in the language asked for, or without one, and
    /// as in the country `iso`, or as in each country here. `Str.` is a Straße
    /// in Bremen, whatever language the answer is to be in, and D-28195 is a
    /// postcode.
    pub fn readings(self: *const Engine, a: Allocator, language: []const u8, iso: []const u8) ![]analysis.Options {
        var all: std.ArrayList(analysis.Options) = .empty;
        try all.append(a, options(language, iso));
        if (iso.len != 0) {
            try addLocales(a, &all, iso);
        } else for (self.locales) |locale| try addLocale(a, &all, locale);
        return all.items;
    }

    fn addLocales(a: Allocator, all: *std.ArrayList(analysis.Options), iso: []const u8) !void {
        const country = analysis.Country.fromIso(iso);
        for (analysis.Options.languages(country)) |language| try addLocale(a, all, .{ .country = country, .language = language });
    }

    fn addLocale(a: Allocator, all: *std.ArrayList(analysis.Options), new: analysis.Options) !void {
        for (all.items) |old| if (std.meta.eql(old, new)) return;
        try all.append(a, new);
    }

    /// The country whose name the last `words` of a text are.
    pub const Ending = struct { region: Region, words: usize };

    pub fn countryAtEnd(self: *const Engine, terms: []const parse.Term, deadline: io.Deadline) !?Ending {
        var found: ?Ending = null;
        for (self.aliases) |alias| {
            if (deadline.expired()) return error.DeadlineExceeded;
            const words = alias.terms.len;
            if (words > terms.len or (found != null and words <= found.?.words)) continue;
            if (parse.sameSequence(terms[terms.len - words ..], alias.terms)) found = .{ .region = alias.region, .words = words };
        }
        return found;
    }

    pub fn within(ending: Ending) Scope {
        return .{ .country = ending.region.id, .country_score = @as(u32, @intCast(ending.words)) * retrieve.weights.city };
    }

    fn interpret(
        self: *const Engine,
        a: Allocator,
        request: Request,
        scratch: *analysis.Scratch,
        deadline: io.Deadline,
    ) ![]const Hypothesis {
        const default_iso = self.defaultIso();
        const language = request.filters.language;
        var out: std.ArrayList(Hypothesis) = .empty;
        switch (request.text) {
            .structured => |fields| {
                const region = if (fields.country.len == 0) Region{ .id = .unknown, .iso = default_iso } else (try self.resolveCountry(a, fields.country, scratch, deadline) orelse return out.items);
                for (try self.readings(a, language, region.iso)) |locale| {
                    try add(a, &out, .{
                        .terms = try parse.parse(a, request.text, locale, region.iso, scratch, deadline),
                        .scope = .{ .country = region.id },
                    });
                }
            },
            .free => |value| {
                if (std.mem.lastIndexOfScalar(u8, value, ',')) |comma| {
                    const suffix = std.mem.trim(u8, value[comma + 1 ..], " \r\n\t");
                    if (try self.resolveCountry(a, suffix, scratch, deadline)) |region| {
                        for (try self.readings(a, language, region.iso)) |locale| {
                            const before = try parse.parse(a, .{ .free = value[0..comma] }, locale, region.iso, scratch, deadline);
                            if (std.ascii.eqlIgnoreCase(suffix, region.iso)) {
                                try add(a, &out, .{ .terms = before, .scope = .{ .country = region.id } });
                                continue;
                            }
                            // Country names such as Luxembourg can also be cities.
                            // Keep the city-qualified interpretation inside that country.
                            const full = try parse.parse(a, request.text, locale, region.iso, scratch, deadline);
                            const score = @as(u32, @intCast(full.len -| before.len)) * retrieve.weights.city;
                            try add(a, &out, .{ .terms = before, .scope = .{ .country = region.id, .country_score = score } });
                            try add(a, &out, .{ .terms = full, .scope = .{ .country = region.id } });
                        }
                        return out.items;
                    }
                }
                for (try self.readings(a, language, default_iso)) |locale| {
                    const terms = try parse.parse(a, request.text, locale, default_iso, scratch, deadline);
                    try add(a, &out, .{ .terms = terms });
                    if (try self.countryAtEnd(terms, deadline)) |ending|
                        try add(a, &out, .{ .terms = terms[0 .. terms.len - ending.words], .scope = within(ending) });
                }
            },
        }
        return out.items;
    }

    /// Most texts are the same in every language.
    fn add(a: Allocator, all: *std.ArrayList(Hypothesis), new: Hypothesis) !void {
        for (all.items) |old| if (std.meta.eql(old.scope, new.scope) and parse.allSame(old.terms, new.terms)) return;
        try all.append(a, new);
    }

    fn resolveCountry(self: *const Engine, a: Allocator, raw: []const u8, scratch: *analysis.Scratch, deadline: io.Deadline) !?Region {
        const name = std.mem.trim(u8, raw, " \r\n\t");
        if (name.len == 0) return null;
        if (name.len == 2) {
            for (self.regions) |region| if (std.ascii.eqlIgnoreCase(name, region.iso)) return region;
        }
        const parsed = try parse.parse(a, .{ .free = name }, .{}, "", scratch, deadline);
        for (self.aliases) |alias| {
            if (deadline.expired()) return error.DeadlineExceeded;
            if (parse.sameSequence(parsed, alias.terms)) return alias.region;
        }
        return null;
    }

    pub fn collect(
        self: *const Engine,
        a: Allocator,
        scope: Scope,
        clauses: []const retrieve.Clause,
        filters: Filters,
        top: *rank.Top,
        deadline: io.Deadline,
    ) !void {
        if (clauses.len == 0) {
            if (scope.country != .unknown) try self.collectAll(scope, filters, top, deadline);
            return;
        }
        for (clauses) |clause| if (clause.streams.items.len == 0) return;
        // The best ones around the point leave little to look for elsewhere.
        const half: u32 = @intFromFloat(filters.pull.near / 2);
        if (filters.near != null and half != 0) try self.collectFrom(a, scope, clauses, filters, top, half, deadline);
        try self.collectFrom(a, scope, clauses, filters, top, 0, deadline);
    }

    /// Passes over places whose bonus for being near is less than `least_bonus`,
    /// but not over all of them.
    fn collectFrom(
        self: *const Engine,
        a: Allocator,
        scope: Scope,
        clauses: []const retrieve.Clause,
        filters: Filters,
        top: *rank.Top,
        least_bonus: u32,
        deadline: io.Deadline,
    ) !void {
        const data = self.bundle.data;
        const counts = self.index.view.header.records;
        var matches: retrieve.Intersection = try .start(a, clauses, data, counts, deadline);
        defer matches.deinit();
        var reach: ?rank.Reach = if (filters.near) |near| .init(near, filters.pull) else null;
        const given = scope.country_score + rank.languageBonus(filters);
        matches.passing = .{
            .zones = &self.zones,
            .limit = .{ .reach = reach, .bounds = filters.bounds },
            .given = given,
            .least_bonus = least_bonus,
        };
        while (try matches.next(deadline)) |match| {
            const document = counts.document(match.hit.id).?;
            const least = top.floor();
            // The places come by their importance.
            const importance = rank.importance(match.hit.importance);
            matches.leaveOut(least, scope.country_score + rank.maxBonus(filters) + importance);
            const most = given + match.text_score + match.asked.mostForWholeName() + importance + retrieve.weights.layers[@backingInt(document.kind)];
            if (most < least) {
                if (reach == null or !reach.?.mayGet(least - most, retrieve.record(data, document).coordinate)) continue;
            }
            const text = try rank.textScore(data, document, match.text_score, match.asked);
            if (try rank.evaluate(data, counts, match.hit, text + scope.country_score, scope.country, filters, deadline)) |candidate|
                top.add(candidate);
        }
    }

    fn collectAll(self: *const Engine, scope: Scope, filters: Filters, top: *rank.Top, deadline: io.Deadline) !void {
        const data = self.bundle.data;
        const counts = self.index.view.header.records;
        for (0..counts.total()) |i| {
            if (i % 1024 == 0 and deadline.expired()) return error.DeadlineExceeded;
            const id: format.RecordId = @intCast(i);
            const source = retrieve.record(data, counts.document(id).?);
            const hit: retrieve.Hit = .{ .id = id, .importance = source.attr.importance };
            if (try rank.evaluate(data, counts, hit, scope.country_score, scope.country, filters, deadline)) |candidate|
                top.add(candidate);
        }
    }
};

pub fn validate(filters: Filters, limit: usize, deadline: io.Deadline) !void {
    if (deadline.expired()) return error.DeadlineExceeded;
    if (limit == 0 or limit > max_results) return error.InvalidGeocodeResultLimit;
    if (filters.language.len > 63) return error.InvalidGeocodeLanguage;
    if (filters.near) |point| if (!point.inRange()) return error.InvalidGeocodeBiasPoint;
    const pull = filters.pull;
    if (!(pull.near >= 0 and pull.near <= (rank.Pull{}).near and pull.importance >= 0 and pull.importance <= 1 and pull.scale_m > 0))
        return error.InvalidGeocodeBias;
    if (filters.bounds) |bounds| if (!bounds.valid()) return error.InvalidGeocodeBounds;
}

pub fn options(language: []const u8, iso: []const u8) analysis.Options {
    var locale = analysis.Options.forIso(iso);
    const requested = analysis.Language.fromTag(language);
    if (requested != .und) locale.language = requested;
    return locale;
}
