// Ported from src/mjolnir/pbfgraphparser.cc and src/mjolnir/graphbuilder.cc
// (Valhalla 3.9.3). An edge is in OSM way orientation, before CSR assembly.
const std = @import("std");
const geo = @import("../geo/root.zig");
const math = @import("../geo/build_math.zig");
const graph = @import("../graph/constants.zig");
const io = @import("../infra/io.zig");
const node_store = @import("node_store.zig");
const osm = @import("osm.zig");
const pbf = @import("pbf/root.zig");
const tags = @import("tags/root.zig");
const usage = @import("node_store/usage.zig");
const way_shape = @import("way_shape.zig");
const checkpoint = @import("checkpoint.zig");
const culdesac = @import("culdesac.zig");
const pedestrian_areas = @import("pedestrian_areas.zig");

const Allocator = std.mem.Allocator;
const Point = geo.FixedLL;
const NodeFlags = tags.NodeAttrs.Flags;

pub const Edge = extern struct {
    way_id: i64,
    from: i64,
    to: i64,
    /// Index into the fixed-point point stream, including both endpoints.
    shape_offset: u64,
    length_m: f64,
    shape_count: u32,
    flags: Flags,
};

pub const Flags = packed struct(u32) {
    way_begin: bool = false,
    way_end: bool = false,
    traffic_signal: bool = false,
    forward_signal: bool = false,
    backward_signal: bool = false,
    stop_sign: bool = false,
    forward_stop: bool = false,
    backward_stop: bool = false,
    yield_sign: bool = false,
    forward_yield: bool = false,
    backward_yield: bool = false,
    direction: bool = false,
    reserved: u20 = 0,

    fn addControl(self: *Flags, node: NodeFlags) void {
        if (node.traffic_signal) {
            self.traffic_signal = true;
            self.forward_signal = node.forward_signal;
            self.backward_signal = node.backward_signal;
        } else if (node.stop_sign) {
            self.stop_sign = true;
            self.forward_stop = node.forward_stop;
            self.backward_stop = node.backward_stop;
            self.direction = node.direction;
        } else if (node.yield_sign) {
            self.yield_sign = true;
            self.forward_yield = node.forward_yield;
            self.backward_yield = node.backward_yield;
            self.direction = node.direction;
        }
    }
};

comptime {
    std.debug.assert(@import("builtin").target.cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Edge) == 48);
    std.debug.assert(@offsetOf(Edge, "way_id") == 0 and @offsetOf(Edge, "from") == 8 and @offsetOf(Edge, "to") == 16);
    std.debug.assert(@offsetOf(Edge, "shape_offset") == 24 and @offsetOf(Edge, "length_m") == 32);
    std.debug.assert(@offsetOf(Edge, "shape_count") == 40 and @offsetOf(Edge, "flags") == 44);
    std.debug.assert(@sizeOf(Point) == 8 and @offsetOf(Point, "lat") == 4);
}

pub const Stats = struct {
    nodes: u64 = 0,
    edges: u64 = 0,
    shape_points: u64 = 0,
    too_short_ways: u64 = 0,
    missing_node_refs: u64 = 0,
    unresolved_ways: u64 = 0,
    self_edges: u64 = 0,
    zero_length_edges: u64 = 0,
    duplicate_edges: u64 = 0,
    bike_share_stations: u64 = 0,
    /// Stations without a street for walking or for cycling close by.
    unconnected_bike_share_stations: u64 = 0,
    /// Squares that can be crossed, and the ways across them.
    pedestrian_areas: u64 = 0,
    pedestrian_area_ways: u64 = 0,
    dataset_ids: ?osm.DatasetIds = null,
};

/// Which streets a graph holds, with the names of Valhalla's options.
pub const Content = struct {
    /// Without them, only those that are private are left out.
    include_driveways: bool = true,
    include_construction: bool = false,
    include_platforms: bool = false,
    /// A street stays if one of the included ways to travel may use it.
    include_driving: bool = true,
    include_bicycle: bool = true,
    include_pedestrian: bool = true,
    /// Tell rest areas and service areas from other service roads.
    use_rest_area: bool = false,
    /// Take towns from the tag `urban` of the nodes and not from how close
    /// the streets are.
    use_urban_tag: bool = false,
    /// Put the stations of bike share schemes into the graph.
    import_bike_share_stations: bool = false,
    /// Lay ways across squares that are mapped as areas.
    pedestrian_areas: bool = false,

    /// What a configuration says. The rest keeps its default.
    pub const Choice = struct {
        include_driveways: ?bool = null,
        include_construction: ?bool = null,
        include_platforms: ?bool = null,
        include_driving: ?bool = null,
        include_bicycle: ?bool = null,
        include_pedestrian: ?bool = null,
        use_rest_area: ?bool = null,
        use_urban_tag: ?bool = null,
        import_bike_share_stations: ?bool = null,
        pedestrian_areas: ?bool = null,

        pub fn over(self: Choice, content: Content) Content {
            var result = content;
            inline for (@typeInfo(Content).@"struct".field_names) |name| {
                if (@field(self, name)) |value| @field(result, name) = value;
            }
            return result;
        }
    };

    pub fn holds(self: Content, attrs: *const tags.WayAttrs) bool {
        if (attrs.flags.pedestrian_area) return false;
        switch (attrs.use) {
            .driveway => if (attrs.private and !self.include_driveways) return false,
            .construction => if (!self.include_construction) return false,
            .platform => if (!self.include_platforms) return false,
            else => {},
        }
        if (self.include_driving and self.include_bicycle and self.include_pedestrian) return true;
        const modes: u16 = @as(u16, @bitCast(attrs.forward_access)) | @as(u16, @bitCast(attrs.backward_access));
        const access: @TypeOf(attrs.forward_access) = @bitCast(modes);
        const driving = access.auto or access.truck or access.moped or access.motorcycle or access.taxi or access.bus or access.hov;
        return (driving and self.include_driving) or (access.bicycle and self.include_bicycle) or
            ((access.pedestrian or access.wheelchair) and self.include_pedestrian);
    }
};

/// Which ids of OSM nodes a graph keeps for its streets.
pub const NodeIds = enum { none, ends, all };

pub const Options = struct {
    scratch_dir: []const u8,
    workers: usize = 0,
    content: Content = .{},
    node_ids: NodeIds = .none,
    deadline: io.Deadline = .none,
};

pub const Output = struct {
    edges: io.File,
    shapes: io.File,
    /// The id of the node at each point, as i64, if all of them are kept.
    node_ids: ?io.File = null,
    /// Where to leave the positions of the nodes, if they are needed later.
    nodes: ?io.File = null,
};

/// Build ordered arrays of Edge and Point in distinct, read/write scratch
/// files. The callback receives way attributes and raw tags whose strings
/// are borrowed until it returns. Publish these results only on success.
/// The allocator must support concurrent use when workers run in parallel.
pub fn build(
    gpa: Allocator,
    source: anytype,
    out: Output,
    options: Options,
    context: anytype,
    comptime consumeWay: fn (@TypeOf(context), i64, tags.WayAttrs, pbf.block.TagIterator) anyerror!void,
) !Stats {
    return buildObserved(gpa, source, out, options, context, consumeWay, null);
}

/// Observe normalized attributes for referenced nodes with tags while the
/// node store is built. An unsorted input replay can revisit a node.
pub fn buildObserved(
    gpa: Allocator,
    source: anytype,
    out: Output,
    options: Options,
    context: anytype,
    comptime consumeWay: fn (@TypeOf(context), i64, tags.WayAttrs, pbf.block.TagIterator) anyerror!void,
    comptime observeNode: ?fn (@TypeOf(context), i64, tags.NodeAttrs) anyerror!void,
) !Stats {
    return buildWithGeometry(gpa, source, out, options, context, consumeWay, observeNode, null);
}

/// Also report loop roads classified by the geometry-dependent parser pass.
pub fn buildWithGeometry(
    gpa: Allocator,
    source: anytype,
    out: Output,
    options: Options,
    context: anytype,
    comptime consumeWay: fn (@TypeOf(context), i64, tags.WayAttrs, pbf.block.TagIterator) anyerror!void,
    comptime observeNode: ?fn (@TypeOf(context), i64, tags.NodeAttrs) anyerror!void,
    comptime observeCuldesac: ?fn (@TypeOf(context), i64) anyerror!void,
) !Stats {
    const store_file = out.nodes orelse try io.File.temporary(options.scratch_dir);
    defer if (out.nodes == null) store_file.close();
    var referenced = try usage.Usage.init(options.scratch_dir);
    defer referenced.deinit();
    var prep = try Preparation.init(gpa, options, observeCuldesac != null);
    defer prep.deinit();
    try prep.selectWays(source, &referenced);
    const store = try prep.collectNodes(source, &referenced, store_file, context, observeNode);
    return generate(gpa, source, out, options, &prep, store, context, consumeWay, observeCuldesac);
}

pub fn generate(
    gpa: Allocator,
    source: anytype,
    out: Output,
    options: Options,
    prep: *Preparation,
    store: node_store.Store,
    context: anytype,
    comptime consumeWay: fn (@TypeOf(context), i64, tags.WayAttrs, pbf.block.TagIterator) anyerror!void,
    comptime observeCuldesac: ?fn (@TypeOf(context), i64) anyerror!void,
) !Stats {
    if (out.edges.fd == out.shapes.fd or (options.node_ids == .all) != (out.node_ids != null)) return error.InvalidEdgeOutput;
    const cuts = try prep.cuts.freeze(options.deadline);
    var used = try usage.Usage.init(options.scratch_dir);
    defer used.deinit();
    try out.edges.truncate(0);
    try out.shapes.truncate(0);
    if (out.node_ids) |file| try file.truncate(0);
    errdefer {
        out.edges.truncate(0) catch {};
        out.shapes.truncate(0) catch {};
        if (out.node_ids) |file| file.truncate(0) catch {};
    }

    const requested = if (options.workers == 0) std.Thread.getCpuCount() catch 1 else options.workers;
    const workers = try gpa.alloc(Worker, @min(requested, max_workers));
    defer gpa.free(workers);
    for (workers) |*worker| worker.init(cuts);
    defer for (workers) |*worker| worker.deinit(gpa);
    const Pass = StreamPass(@TypeOf(context), consumeWay);
    var pass: Pass = .{
        .gpa = gpa,
        .options = options,
        .context = context,
        .out = out,
        .workers = workers,
        .shared = .{ .store = store, .controls = &prep.controls, .options = options, .culdesacs = &prep.culdesacs },
        .used = &used,
        .culdesacs = &prep.culdesacs,
        .stats = .{ .too_short_ways = prep.too_short_ways, .dataset_ids = prep.dataset_ids },
    };
    defer pass.deinit();
    try source.forEach(gpa, options.deadline, &pass, Pass.visit);
    if (observeCuldesac) |observe| try prep.culdesacs.finish(context, observe, options.deadline);
    return pass.stats;
}

fn transform(
    scratch: *tags.Scratch,
    way: pbf.block.Way,
    options: Options,
) !?tags.WayAttrs {
    var attrs = try tags.transformWay(scratch, way.tags, options.deadline) orelse return null;
    if (!options.content.holds(&attrs)) return null;
    if (options.content.use_rest_area and std.mem.eql(u8, scratch.text(.service) orelse "", "rest_area") and attrs.use != .construction)
        attrs.use = if (scratch.id(.amenity) == .yes) .service_area else .rest_area;
    return attrs;
}

const Controls = std.AutoHashMapUnmanaged(i64, NodeFlags);
const Refs = std.ArrayList(i64);
const Occurrences = std.AutoHashMapUnmanaged(i64, usize);

fn loadRefs(gpa: Allocator, refs: *Refs, way: pbf.block.Way) !void {
    refs.clearRetainingCapacity();
    var iter = way.refs;
    while (try iter.next()) |id| try refs.append(gpa, id);
}

fn shapeOf(refs: []const i64) way_shape.Shape {
    if (refs.len < 2) return .short;
    return if (refs[0] == refs[refs.len - 1]) .closed else .open;
}

pub const ControlEntry = extern struct {
    id: i64,
    flags: u16,
    reserved: u16 = 0,
    padding: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(ControlEntry) == 16 and @offsetOf(ControlEntry, "flags") == 8);
}

const SelectionStats = struct {
    selected_ways: u64,
    too_short_ways: u64,
    max_changeset: u64 = 0,
};

pub fn saveUsage(tx: *checkpoint.Transaction, store: *usage.Usage, directory: checkpoint.Artifact, leaves: checkpoint.Artifact) !void {
    const frozen = try store.freeze(tx.deadline);
    const compact = try tx.create(directory);
    defer compact.close();
    try usage.directory.write(frozen.dir, compact, tx.deadline);
    try compact.sync();
    try tx.stash(leaves, frozen.leaves);
}

pub fn loadUsage(out: *usage.Usage, saved: *const checkpoint.Existing, scratch: []const u8, directory: checkpoint.Artifact, leaves: checkpoint.Artifact, deadline: io.Deadline) !void {
    const leaf = try loadUsageFile(saved, scratch, leaves, null, deadline);
    errdefer leaf.close();
    const dir = try loadUsageFile(saved, scratch, directory, try usage.Usage.maxDirectoryBranches(leaf), deadline);
    errdefer dir.close();
    try out.reopen(dir, leaf);
}

fn loadUsageFile(saved: *const checkpoint.Existing, scratch: []const u8, key: checkpoint.Artifact, max_branches: ?u64, deadline: io.Deadline) !io.File {
    const source = try saved.read(key, deadline);
    defer source.close();
    const target = try io.File.temporary(scratch);
    errdefer target.close();
    if (max_branches) |max| if (try usage.directory.restore(source, target, max, deadline)) return target;
    _ = try checkpoint.transfer(source, target, deadline);
    return target;
}

pub const Preparation = struct {
    gpa: Allocator,
    options: Options,
    cuts: usage.Usage,
    controls: Controls = .empty,
    scratch: tags.Scratch = .{},
    refs: Refs = .empty,
    last: Occurrences = .empty,
    track_culdesacs: bool,
    culdesacs: culdesac.Tracker = .{},
    too_short_ways: u64 = 0,
    selected_ways: u64 = 0,
    dataset_ids: osm.DatasetIds = .{},

    pub fn init(gpa: Allocator, options: Options, track_culdesacs: bool) !Preparation {
        return .{
            .gpa = gpa,
            .options = options,
            .cuts = try usage.Usage.init(options.scratch_dir),
            .track_culdesacs = track_culdesacs,
        };
    }

    pub fn selectWays(self: *Preparation, source: anytype, referenced: *usage.Usage) !void {
        try node_store.markReferenced(self.gpa, source, referenced, self.options.deadline, self, include);
        if (self.options.content.pedestrian_areas) try pedestrian_areas.mark(self.gpa, source, referenced, self.options);
    }

    pub fn collectNodes(
        self: *Preparation,
        source: anytype,
        referenced: *usage.Usage,
        output: io.File,
        context: anytype,
        comptime observeNodeAttrs: ?fn (@TypeOf(context), i64, tags.NodeAttrs) anyerror!void,
    ) !node_store.Store {
        const Observe = struct {
            preparation: *Preparation,
            target: @TypeOf(context),

            fn accept(observer: *@This(), node: pbf.block.Node) !void {
                if (try observer.preparation.observeNode(node)) |attrs| {
                    if (observeNodeAttrs) |func| try func(observer.target, node.id, attrs);
                }
            }
        };
        var observer: Observe = .{ .preparation = self, .target = context };
        return node_store.collectReferenced(self.gpa, source, referenced, output, .{
            .scratch_dir = self.options.scratch_dir,
            .deadline = self.options.deadline,
            .dataset_ids = &self.dataset_ids,
        }, &observer, Observe.accept);
    }

    pub fn saveTags(self: *Preparation, tx: *checkpoint.Transaction) !void {
        try saveUsage(tx, &self.cuts, .cuts_directory, .cuts_leaves);
        try tx.writeArray(self.culdesacs.candidates.items, .loops);
        try tx.writeArray(self.culdesacs.refs.items, .loop_refs);
        try tx.writeJson(self.gpa, SelectionStats{
            .selected_ways = self.selected_ways,
            .too_short_ways = self.too_short_ways,
            .max_changeset = self.dataset_ids.max_changeset,
        }, .source_stats);
    }

    pub fn loadTags(self: *Preparation, saved: *const checkpoint.Existing) !void {
        const loops = try saved.map(.loops, self.options.deadline);
        defer loops.unmap();
        const refs = try saved.map(.loop_refs, self.options.deadline);
        defer refs.unmap();
        try self.culdesacs.restore(
            self.gpa,
            try checkpoint.array(culdesac.Candidate, loops),
            try checkpoint.array(i64, refs),
            self.options.deadline,
        );
        const stats = try saved.readJson(SelectionStats, self.gpa, .source_stats, self.options.deadline);
        defer stats.deinit();
        self.selected_ways = stats.value.selected_ways;
        self.too_short_ways = stats.value.too_short_ways;
        self.dataset_ids.max_changeset = stats.value.max_changeset;
    }

    pub fn saveNodes(self: *Preparation, tx: *checkpoint.Transaction) !void {
        try tx.writeJson(self.gpa, self.dataset_ids, .source_stats);
        try saveUsage(tx, &self.cuts, .cuts_directory, .cuts_leaves);
        const file = try tx.create(.controls);
        defer file.close();
        var iter = self.controls.iterator();
        var offset: u64 = 0;
        while (iter.next()) |entry| {
            try checkDeadline(self.options.deadline, @intCast(offset / @sizeOf(ControlEntry)));
            const row: ControlEntry = .{ .id = entry.key_ptr.*, .flags = @bitCast(entry.value_ptr.*) };
            try file.pwriteAll(std.mem.asBytes(&row), offset);
            offset += @sizeOf(ControlEntry);
        }
        try file.sync();
    }

    pub fn loadNodes(self: *Preparation, saved: *const checkpoint.Existing) !void {
        if (saved.manifest.files.get(.source_stats) != null) {
            const ids = try saved.readJson(osm.DatasetIds, self.gpa, .source_stats, self.options.deadline);
            defer ids.deinit();
            self.dataset_ids = ids.value;
        }
        const mapped = try saved.map(.controls, self.options.deadline);
        defer mapped.unmap();
        for (try checkpoint.array(ControlEntry, mapped), 0..) |entry, i| {
            try checkDeadline(self.options.deadline, i);
            try self.controls.put(self.gpa, entry.id, @bitCast(entry.flags));
        }
    }

    pub fn loadCuts(self: *Preparation, saved: *const checkpoint.Existing) !void {
        const old_dir = self.cuts.dir;
        const old_leaves = self.cuts.leaves;
        try loadUsage(&self.cuts, saved, self.options.scratch_dir, .cuts_directory, .cuts_leaves, self.options.deadline);
        old_leaves.close();
        old_dir.close();
    }

    pub fn deinit(self: *Preparation) void {
        self.cuts.deinit();
        self.controls.deinit(self.gpa);
        self.refs.deinit(self.gpa);
        self.last.deinit(self.gpa);
        self.culdesacs.deinit(self.gpa);
    }

    fn include(self: *Preparation, way: *const pbf.block.Way) !bool {
        const attrs = try tags.transformWay(&self.scratch, way.tags, self.options.deadline) orelse return false;
        try loadRefs(self.gpa, &self.refs, way.*);
        const refs = self.refs.items;
        const shape = shapeOf(refs);
        if (shape == .short) {
            self.too_short_ways += 1;
            return false;
        }
        if (!try way_shape.accepts(shape, way.tags)) return false;
        self.dataset_ids.max_changeset = @max(self.dataset_ids.max_changeset, way.changeset);
        if (!self.options.content.holds(&attrs)) return false;
        _ = try self.cuts.insert(usage.keyFor(refs[0]));
        _ = try self.cuts.insert(usage.keyFor(refs[refs.len - 1]));
        self.last.clearRetainingCapacity();
        var repeated = false;
        for (refs, 0..) |id, i| {
            try checkDeadline(self.options.deadline, i);
            const seen = try self.last.getOrPut(self.gpa, id);
            if (seen.found_existing) {
                repeated = true;
                const prev = seen.value_ptr.*;
                const midpoint = refs[prev + (i - prev) / 2];
                _ = try self.cuts.insert(usage.keyFor(midpoint));
            }
            seen.value_ptr.* = i;
        }
        if (self.track_culdesacs and repeated and !attrs.flags.roundabout and attrs.use == .road and
            @backingInt(attrs.road_class) > @backingInt(@TypeOf(attrs.road_class).tertiary))
            try self.culdesacs.candidate(self.gpa, way.id, refs, &self.last, self.options.deadline);
        self.selected_ways += 1;
        return true;
    }

    fn observeNode(self: *Preparation, node: pbf.block.Node) !?tags.NodeAttrs {
        var input = node.tags;
        if (try input.next() == null) return null;
        const attrs = (try tags.transformNode(&self.scratch, node.tags, self.options.deadline)).?;
        switch (attrs.type) {
            .gate,
            .bollard,
            .toll_booth,
            .parking,
            .border_control,
            .toll_gantry,
            .sump_buster,
            .building_entrance,
            .elevator,
            => _ = try self.cuts.insert(usage.keyFor(node.id)),
            else => {},
        }
        if (attrs.flags.traffic_signal or attrs.flags.stop_sign or attrs.flags.yield_sign)
            try self.controls.put(self.gpa, node.id, attrs.flags);
        return attrs;
    }
};

const max_workers = 16;
const ways_per_worker = 64;

const Shared = struct {
    store: node_store.Store,
    controls: *const Controls,
    options: Options,
    culdesacs: *const culdesac.Tracker,
};

const WayRecord = struct {
    source: pbf.block.Way,
    attrs: tags.WayAttrs,
};

const Candidate = struct {
    /// A ref seen once at the end of its only way has just one incident edge.
    can_overlap: bool,
    /// Canonical orientation is from the lower to the higher OSM node ID.
    shape_hash: u64,
};

const Worker = struct {
    cuts: usage.Usage.Cursor,
    cursor: node_store.Cursor,
    scratch: tags.Scratch,
    refs: Refs,
    last: Occurrences,
    locations: std.ArrayList(?node_store.Location),
    doubled_back: std.ArrayList(bool),
    ways: std.ArrayList(WayRecord),
    edges: std.ArrayList(Edge),
    shapes: std.ArrayList(Point),
    /// Parallel to the shapes if all ids are kept.
    node_ids: std.ArrayList(i64),
    candidates: std.ArrayList(Candidate),
    road_occurrences: std.ArrayList(culdesac.Occurrence),
    stats: Stats,
    result: anyerror!void,

    fn init(self: *Worker, cuts: usage.Usage.View) void {
        cuts.initCursor(&self.cuts);
        self.cursor.reset();
        self.scratch = .{};
        self.refs = .empty;
        self.last = .empty;
        self.locations = .empty;
        self.doubled_back = .empty;
        self.ways = .empty;
        self.edges = .empty;
        self.shapes = .empty;
        self.node_ids = .empty;
        self.candidates = .empty;
        self.road_occurrences = .empty;
        self.stats = .{};
        self.result = {};
    }

    fn deinit(self: *Worker, gpa: Allocator) void {
        self.refs.deinit(gpa);
        self.last.deinit(gpa);
        self.locations.deinit(gpa);
        self.doubled_back.deinit(gpa);
        self.ways.deinit(gpa);
        self.edges.deinit(gpa);
        self.shapes.deinit(gpa);
        self.node_ids.deinit(gpa);
        self.candidates.deinit(gpa);
        self.road_occurrences.deinit(gpa);
    }

    fn run(self: *Worker, gpa: Allocator, shared: *const Shared, ways: []const pbf.block.Way) void {
        self.ways.clearRetainingCapacity();
        self.edges.clearRetainingCapacity();
        self.shapes.clearRetainingCapacity();
        self.node_ids.clearRetainingCapacity();
        self.candidates.clearRetainingCapacity();
        self.road_occurrences.clearRetainingCapacity();
        self.stats = .{};
        self.result = self.process(gpa, shared, ways);
    }

    fn process(self: *Worker, gpa: Allocator, shared: *const Shared, ways: []const pbf.block.Way) !void {
        for (ways) |way| {
            var attrs = try transform(&self.scratch, way, shared.options) orelse continue;
            try loadRefs(gpa, &self.refs, way);
            const refs = self.refs.items;
            if (!try way_shape.accepts(shapeOf(refs), way.tags)) continue;

            try self.locations.resize(gpa, refs.len);
            const locations = self.locations.items;
            const deadline = shared.options.deadline;
            try self.cursor.lookupBatch(shared.store, refs, locations, deadline);
            var missing: usize = 0;
            const track = attrs.use == .road and shared.culdesacs.owners.count() != 0;
            for (locations, refs, 0..) |loc, id, i| {
                try checkDeadline(deadline, i);
                missing += @intFromBool(loc == null);
                if (track and shared.culdesacs.track(id)) {
                    try self.road_occurrences.append(gpa, .{ .node_id = id, .way_id = way.id });
                }
            }
            if (missing > 0) {
                self.stats.missing_node_refs += missing;
                self.stats.unresolved_ways += 1;
                self.stats.too_short_ways += @intFromBool(refs.len - missing < 2);
                continue;
            }
            const start_edge = self.edges.items.len;
            const base = self.shapes.items.len;
            const points = try self.shapes.addManyAsSlice(gpa, refs.len);
            for (points, locations, 0..) |*point, loc, i| {
                try checkDeadline(deadline, i);
                point.* = .{ .lat = loc.?.lat, .lng = loc.?.lon };
            }
            if (attrs.ferry_duration_s != 0) {
                var length: f64 = 0;
                for (points[0 .. points.len - 1], points[1..], 0..) |from, to, i| {
                    try checkDeadline(deadline, i);
                    length += from.toPoint().distanceWith(to.toPoint(), math);
                }
                const seconds: f64 = @floatFromInt(attrs.ferry_duration_s);
                attrs.ferry_speed = @intFromFloat(std.math.clamp(length * 3.6 / seconds, 1, graph.max_assumed_speed));
            }
            try self.split(gpa, shared, way.id, base);
            if (start_edge == self.edges.items.len) {
                self.shapes.shrinkRetainingCapacity(base);
            } else {
                if (shared.options.node_ids == .all) try self.node_ids.appendSlice(gpa, refs);
                try self.ways.append(gpa, .{ .source = way, .attrs = attrs });
            }
        }
    }

    fn markFolded(self: *Worker, gpa: Allocator, deadline: io.Deadline) !void {
        const refs = self.refs.items;
        try self.doubled_back.resize(gpa, refs.len);
        self.last.clearRetainingCapacity();
        for (refs, self.doubled_back.items, 0..) |id, *folded, i| {
            try checkDeadline(deadline, i);
            const got = try self.last.getOrPut(gpa, id);
            const prev = if (got.found_existing) got.value_ptr.* else i;
            const flatten = prev > 0 and i + 1 < refs.len and refs[i + 1] == refs[prev - 1];
            const unflatten = i > 0 and prev + 1 < refs.len and refs[i - 1] == refs[prev + 1];
            folded.* = flatten or unflatten;
            got.value_ptr.* = i;
        }
    }

    fn split(self: *Worker, gpa: Allocator, shared: *const Shared, way_id: i64, base: usize) !void {
        const refs = self.refs.items;
        const points = self.shapes.items[base..];
        const locations = self.locations.items;
        const deadline = shared.options.deadline;
        try self.markFolded(gpa, deadline);
        const folded = self.doubled_back.items;

        var start: usize = 0;
        var end: usize = 1;
        var length: f64 = 0;
        var flags: Flags = .{ .way_begin = true };
        while (end < refs.len) : (end += 1) {
            try checkDeadline(deadline, end - 1);
            length += points[end].toPoint().distanceWith(points[end - 1].toPoint(), math);
            const id = refs[end];
            if (end + 1 != refs.len and locations[end].?.uses < 2 and
                !try self.cuts.contains(usage.keyFor(id)))
            {
                if (shared.controls.get(id)) |signal| flags.addControl(signal);
                continue;
            }

            flags.way_end = end + 1 == refs.len;
            self.stats.zero_length_edges += @intFromBool(length == 0);
            if (refs[start] == id) {
                self.stats.self_edges += 1;
            } else {
                const count = std.math.cast(u32, end - start + 1) orelse return error.ShapeTooLarge;
                try self.edges.append(gpa, .{
                    .way_id = way_id,
                    .from = refs[start],
                    .to = id,
                    .shape_offset = base + start,
                    .length_m = length,
                    .shape_count = count,
                    .flags = flags,
                });
                const can_overlap = (start != 0 or locations[start].?.uses > 1) and
                    (end + 1 != refs.len or locations[end].?.uses > 1);
                const hash = if (can_overlap)
                    try hashShape(points[start .. end + 1], refs[start] > id, deadline)
                else
                    0;
                try self.candidates.append(gpa, .{ .can_overlap = can_overlap, .shape_hash = hash });
            }

            // GraphBuilder skips the return side of a folded sequence once
            // it reaches a cut where two consecutive refs are marked folded.
            while (end + 1 < refs.len and folded[end] and folded[end + 1]) {
                try checkDeadline(deadline, end);
                end += 1;
            }
            start = end;
            length = 0;
            flags = .{};
        }
    }
};

fn checkDeadline(deadline: io.Deadline, i: usize) error{DeadlineExceeded}!void {
    if (i % 256 == 0 and deadline.expired()) return error.DeadlineExceeded;
}

fn hashShape(shape: []const Point, reverse: bool, deadline: io.Deadline) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (0..shape.len) |i| {
        try checkDeadline(deadline, i);
        const index = if (reverse) shape.len - 1 - i else i;
        hash.update(std.mem.asBytes(&shape[index]));
    }
    return hash.final();
}

const DuplicateIndex = struct {
    const Key = struct { low: i64, high: i64, hash: u64 };
    const Entry = struct {
        offset: u64,
        count: u32,
        reverse: bool,
        next: ?u32,
    };

    by_key: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    fn deinit(self: *DuplicateIndex, gpa: Allocator) void {
        self.by_key.deinit(gpa);
        self.entries.deinit(gpa);
    }

    fn insert(
        self: *DuplicateIndex,
        gpa: Allocator,
        file: io.File,
        edge: Edge,
        shape: []const Point,
        hash: u64,
        deadline: io.Deadline,
    ) !bool {
        const key: Key = .{ .low = @min(edge.from, edge.to), .high = @max(edge.from, edge.to), .hash = hash };
        const head = try self.by_key.getOrPut(gpa, key);
        const first = if (head.found_existing) head.value_ptr.* else null;
        var current = first;
        const reverse = edge.from > edge.to;
        while (current) |index| {
            if (deadline.expired()) return error.DeadlineExceeded;
            const candidate = self.entries.items[index];
            if (candidate.count == edge.shape_count and
                try sameShape(file, candidate.offset, shape, candidate.reverse != reverse, deadline)) return false;
            current = candidate.next;
        }
        head.value_ptr.* = std.math.cast(u32, self.entries.items.len) orelse return error.TooManyEdges;
        try self.entries.append(gpa, .{
            .offset = edge.shape_offset,
            .count = edge.shape_count,
            .reverse = reverse,
            .next = first,
        });
        return true;
    }
};

fn sameShape(file: io.File, offset: u64, shape: []const Point, reverse: bool, deadline: io.Deadline) !bool {
    var stash: [128]Point = undefined;
    var i: usize = 0;
    while (i < shape.len) {
        if (deadline.expired()) return error.DeadlineExceeded;
        const count = @min(stash.len, shape.len - i);
        const bytes = std.mem.sliceAsBytes(stash[0..count]);
        try file.preadAll(bytes, (offset + i) * @sizeOf(Point));
        for (stash[0..count], i..) |point, j| {
            const here = shape[if (reverse) shape.len - 1 - j else j];
            if (here.lng != point.lng or here.lat != point.lat) return false;
        }
        i += count;
    }
    return true;
}

fn StreamPass(comptime Context: type, comptime consumeWay: anytype) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        options: Options,
        context: Context,
        out: Output,
        workers: []Worker,
        shared: Shared,
        used: *usage.Usage,
        culdesacs: *culdesac.Tracker,
        duplicates: DuplicateIndex = .{},
        stats: Stats,
        scratch: pbf.block.Scratch = .{},
        ways: std.ArrayList(pbf.block.Way) = .empty,

        fn deinit(self: *Self) void {
            self.duplicates.deinit(self.gpa);
            self.scratch.deinit(self.gpa);
            self.ways.deinit(self.gpa);
        }

        fn visit(self: *Self, _: usize, bytes: []const u8) !void {
            const deadline = self.options.deadline;
            const block = try self.scratch.decode(self.gpa, bytes, deadline);
            self.ways.clearRetainingCapacity();
            var iter = block.ways();
            while (try iter.next()) |way| try self.ways.append(self.gpa, way);
            const ways = self.ways.items;
            if (ways.len == 0) return;

            const count = @min(self.workers.len, 1 + (ways.len - 1) / ways_per_worker);
            var threads: [max_workers - 1]std.Thread = undefined;
            var started: usize = 0;
            errdefer for (threads[0..started]) |thread| thread.join();
            var start: usize = 0;
            for (self.workers[0..count], 0..) |*worker, i| {
                const end = start + ways.len / count + @intFromBool(i < ways.len % count);
                if (i + 1 == count) {
                    worker.run(self.gpa, &self.shared, ways[start..end]);
                } else {
                    threads[started] = try std.Thread.spawn(.{}, Worker.run, .{ worker, self.gpa, &self.shared, ways[start..end] });
                    started += 1;
                }
                start = end;
            }
            for (threads[0..started]) |thread| thread.join();
            started = 0;

            for (self.workers[0..count]) |*worker| try worker.result;
            for (self.workers[0..count]) |*worker| try self.publish(worker);
        }

        fn publish(self: *Self, worker: *Worker) !void {
            self.stats.too_short_ways += worker.stats.too_short_ways;
            self.stats.missing_node_refs += worker.stats.missing_node_refs;
            self.stats.unresolved_ways += worker.stats.unresolved_ways;
            self.stats.self_edges += worker.stats.self_edges;
            self.stats.zero_length_edges += worker.stats.zero_length_edges;
            const deadline = self.options.deadline;
            for (worker.road_occurrences.items, 0..) |occurrence, i| {
                try checkDeadline(deadline, i);
                self.culdesacs.observe(occurrence);
            }
            if (worker.edges.items.len == 0) return;

            const base = self.stats.shape_points;
            const shape_bytes = std.mem.sliceAsBytes(worker.shapes.items);
            try self.out.shapes.pwriteAll(shape_bytes, base * @sizeOf(Point));
            if (self.out.node_ids) |file| try file.pwriteAll(std.mem.sliceAsBytes(worker.node_ids.items), base * @sizeOf(i64));
            for (worker.ways.items, 0..) |way, i| {
                try checkDeadline(deadline, i);
                try consumeWay(self.context, way.source.id, way.attrs, way.source.tags);
            }
            for (worker.edges.items, worker.candidates.items, 0..) |*edge, candidate, i| {
                try checkDeadline(deadline, i);
                const shape = worker.shapes.items[@intCast(edge.shape_offset)..][0..edge.shape_count];
                edge.shape_offset += base;
                self.stats.nodes += @intFromBool(try self.used.insert(usage.keyFor(edge.from)));
                self.stats.nodes += @intFromBool(try self.used.insert(usage.keyFor(edge.to)));
                if (candidate.can_overlap and
                    !try self.duplicates.insert(self.gpa, self.out.shapes, edge.*, shape, candidate.shape_hash, deadline))
                    self.stats.duplicate_edges += 1;
            }
            const edge_bytes = std.mem.sliceAsBytes(worker.edges.items);
            try self.out.edges.pwriteAll(edge_bytes, self.stats.edges * @sizeOf(Edge));
            self.stats.shape_points += worker.shapes.items.len;
            self.stats.edges += worker.edges.items.len;
        }
    };
}
