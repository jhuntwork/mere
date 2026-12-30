const std = @import("std");
const repeat = @import("repeat.zig").repeat;
const mere = @import("mere.zig");
const Context = mere.Context;
const package = @import("package.zig");
const pin = @import("pin.zig");
const store = @import("store.zig");
const RepoCache = @import("repocache.zig").RepoCache;
const RepoDB = @import("repodb.zig").RepoDB;
const version_constraint = @import("version_constraint.zig");
const errors = @import("errors.zig");
const builtin = @import("builtin");
const Std = errors.StandardErrors;
const max_requirement_depth: usize = 512;

pub const ResolverError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || Std.CorruptData || error{
    PackageNotFound,
    ConflictingProvisions,
    UnsatisfiableDependencies,
};

pub const ResolvedPackage = struct {
    pkg: package.Package,
    repocache: *RepoCache,
    install_order: usize,
    scc_id: usize,
    from_pin: bool = false,
    pinned_store_path: ?[]const u8 = null,
    requested: bool = false,
    constraint_expr: ?[]const u8 = null,
    /// Package names this package directly depends on (extracted from the dependency graph).
    dependency_names: []const []const u8 = &.{},
};

pub const ResolutionResult = struct {
    packages: []ResolvedPackage,
    sccs: [][]usize,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ResolutionResult) void {
        for (self.packages) |*resolved| {
            for (resolved.dependency_names) |name| self.allocator.free(name);
            if (resolved.dependency_names.len > 0) self.allocator.free(resolved.dependency_names);
            resolved.pkg.deinit();
        }
        self.allocator.free(self.packages);

        for (self.sccs) |scc| {
            self.allocator.free(scc);
        }
        self.allocator.free(self.sccs);
    }
};

pub const Requirement = struct {
    name: []const u8,
    constraint_expr: ?[]const u8 = null,
    content_hash: ?[]const u8 = null,
};

pub const PreferredSelection = struct {
    name: []const u8,
    version: []const u8,
    release: u32,
    arch: []const u8,
    content_hash: []const u8,
    allow_upgrade: bool = true,
};

fn preferredAllowsUpgrade(name: []const u8, selections: []const PreferredSelection) bool {
    for (selections) |selection| {
        if (std.mem.eql(u8, selection.name, name)) return selection.allow_upgrade;
    }
    return true;
}

const GraphNode = struct {
    pkg_key: []const u8,
    pkg: ?package.Package,
    repocache: *RepoCache,
    index: ?usize = null,
    low_link: ?usize = null,
    on_stack: bool = false,
    dependencies: std.ArrayList([]const u8),

    fn deinit(self: *GraphNode, allocator: std.mem.Allocator) void {
        allocator.free(self.pkg_key);
        if (self.pkg) |*pkg| {
            pkg.deinit();
        }
        for (self.dependencies.items) |dep_key| {
            allocator.free(dep_key);
        }
        self.dependencies.deinit(allocator);
    }
};

const DependencyGraph = struct {
    nodes: std.StringHashMap(GraphNode),
    allocator: std.mem.Allocator,
    /// Package name to the content hash a top-level requirement locks it
    /// to. Every requirement for that name, including dependencies reached
    /// while resolving another package, must select that artifact.
    locked_hashes: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn lockedHash(self: *const DependencyGraph, name: []const u8) ?[]const u8 {
        return self.locked_hashes.get(name);
    }

    fn init(allocator: std.mem.Allocator) DependencyGraph {
        return .{
            .nodes = std.StringHashMap(GraphNode).init(allocator),
            .allocator = allocator,
        };
    }

    fn deinit(self: *DependencyGraph) void {
        self.locked_hashes.deinit(self.allocator);
        var iter = self.nodes.iterator();
        while (iter.next()) |entry| {
            var node = entry.value_ptr;
            node.deinit(self.allocator);
        }
        self.nodes.deinit();
    }

    fn addNode(
        self: *DependencyGraph,
        pkg_key: []const u8,
        pkg: package.Package,
        repocache: *RepoCache,
    ) ResolverError!void {
        if (self.nodes.contains(pkg_key)) return;

        const key_copy = self.allocator.dupe(u8, pkg_key) catch {
            return ResolverError.OutOfMemory;
        };
        errdefer self.allocator.free(key_copy);

        var node = GraphNode{
            .pkg_key = key_copy,
            .pkg = pkg,
            .repocache = repocache,
            .dependencies = .empty,
        };

        self.nodes.put(key_copy, node) catch {
            var mutable = pkg;
            mutable.deinit();
            node.deinit(self.allocator);
            return ResolverError.OutOfMemory;
        };
    }

    fn addEdge(self: *DependencyGraph, pkg_key: []const u8, dep_key: []const u8) ResolverError!bool {
        var node = self.nodes.getPtr(pkg_key) orelse return ResolverError.PackageNotFound;
        for (node.dependencies.items) |existing| {
            if (std.mem.eql(u8, existing, dep_key)) {
                return false;
            }
        }
        const dep_copy = self.allocator.dupe(u8, dep_key) catch {
            return ResolverError.OutOfMemory;
        };
        node.dependencies.append(self.allocator, dep_copy) catch {
            self.allocator.free(dep_copy);
            return ResolverError.OutOfMemory;
        };
        return true;
    }
};

const TarjanState = struct {
    index_counter: usize = 0,
    stack: std.ArrayList([]const u8),
    sccs: std.ArrayList(std.ArrayList([]const u8)),
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) TarjanState {
        return .{
            .stack = .empty,
            .sccs = .empty,
            .allocator = allocator,
        };
    }

    fn deinit(self: *TarjanState) void {
        self.stack.deinit(self.allocator);
        for (self.sccs.items) |*scc| {
            scc.deinit(self.allocator);
        }
        self.sccs.deinit(self.allocator);
    }
};

fn tarjanStrongConnect(
    graph: *DependencyGraph,
    state: *TarjanState,
    pkg_key: []const u8,
) ResolverError!void {
    var node = graph.nodes.getPtr(pkg_key) orelse return ResolverError.PackageNotFound;

    node.index = state.index_counter;
    node.low_link = state.index_counter;
    state.index_counter += 1;

    state.stack.append(state.allocator, pkg_key) catch {
        return ResolverError.OutOfMemory;
    };
    node.on_stack = true;

    for (node.dependencies.items) |dep_key| {
        const dep_node = graph.nodes.getPtr(dep_key) orelse continue;

        if (dep_node.index == null) {
            try tarjanStrongConnect(graph, state, dep_key);
            const updated_dep = graph.nodes.getPtr(dep_key) orelse unreachable;
            const current = graph.nodes.getPtr(pkg_key) orelse unreachable;
            current.low_link = @min(current.low_link.?, updated_dep.low_link.?);
        } else if (dep_node.on_stack) {
            const current = graph.nodes.getPtr(pkg_key) orelse unreachable;
            current.low_link = @min(current.low_link.?, dep_node.index.?);
        }
    }

    const current_node = graph.nodes.getPtr(pkg_key) orelse unreachable;
    if (current_node.low_link == current_node.index) {
        var scc: std.ArrayList([]const u8) = .empty;

        while (true) {
            const w = state.stack.pop() orelse unreachable; // Stack should never be empty here
            var w_node = graph.nodes.getPtr(w) orelse unreachable;
            w_node.on_stack = false;

            scc.append(state.allocator, w) catch {
                scc.deinit(state.allocator);
                return ResolverError.OutOfMemory;
            };

            if (std.mem.eql(u8, w, pkg_key)) break;
        }

        state.sccs.append(state.allocator, scc) catch {
            scc.deinit(state.allocator);
            return ResolverError.OutOfMemory;
        };
    }
}

fn findSCCs(graph: *DependencyGraph, allocator: std.mem.Allocator) ResolverError![][]const []const u8 {
    var state = TarjanState.init(allocator);
    defer state.deinit();

    var iter = graph.nodes.iterator();
    while (iter.next()) |entry| {
        const node = entry.value_ptr;
        if (node.index == null) {
            try tarjanStrongConnect(graph, &state, node.pkg_key);
        }
    }

    // Convert to owned slice
    const result = allocator.alloc([]const []const u8, state.sccs.items.len) catch {
        return ResolverError.OutOfMemory;
    };
    errdefer allocator.free(result);

    for (state.sccs.items, 0..) |scc, i| {
        const scc_slice = allocator.alloc([]const u8, scc.items.len) catch {
            return ResolverError.OutOfMemory;
        };
        @memcpy(scc_slice, scc.items);
        result[i] = scc_slice;
    }

    return result;
}

fn topologicalSort(
    graph: *DependencyGraph,
    sccs: []const []const []const u8,
    allocator: std.mem.Allocator,
) ResolverError!std.StringHashMap(usize) {
    var pkg_to_scc = std.StringHashMap(usize).init(allocator);
    defer pkg_to_scc.deinit();

    for (sccs, 0..) |scc, scc_idx| {
        for (scc) |pkg_key| {
            pkg_to_scc.put(pkg_key, scc_idx) catch {
                return ResolverError.OutOfMemory;
            };
        }
    }

    var scc_in_degree = allocator.alloc(usize, sccs.len) catch {
        return ResolverError.OutOfMemory;
    };
    defer allocator.free(scc_in_degree);
    @memset(scc_in_degree, 0);

    const scc_adj = allocator.alloc(std.ArrayList(usize), sccs.len) catch {
        return ResolverError.OutOfMemory;
    };
    defer {
        for (scc_adj) |*neighbors| {
            neighbors.deinit(allocator);
        }
        allocator.free(scc_adj);
    }
    for (scc_adj) |*neighbors| {
        neighbors.* = .empty;
    }

    var seen_edges = std.AutoHashMap(u128, void).init(allocator);
    defer seen_edges.deinit();

    var iter = graph.nodes.iterator();
    while (iter.next()) |entry| {
        const node = entry.value_ptr;
        const from_scc = pkg_to_scc.get(node.pkg_key) orelse continue;

        for (node.dependencies.items) |dep_key| {
            const to_scc = pkg_to_scc.get(dep_key) orelse continue;
            if (from_scc != to_scc) {
                const edge_key = (@as(u128, from_scc) << 64) | @as(u128, to_scc);
                if (seen_edges.contains(edge_key)) continue;
                seen_edges.put(edge_key, {}) catch {
                    return ResolverError.OutOfMemory;
                };
                scc_in_degree[to_scc] += 1;
                scc_adj[from_scc].append(allocator, to_scc) catch {
                    return ResolverError.OutOfMemory;
                };
            }
        }
    }

    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(allocator);

    for (scc_in_degree, 0..) |degree, scc_idx| {
        if (degree == 0) {
            queue.append(allocator, scc_idx) catch {
                return ResolverError.OutOfMemory;
            };
        }
    }

    var scc_order: std.ArrayList(usize) = .empty;
    defer scc_order.deinit(allocator);

    var queue_head: usize = 0;
    while (queue_head < queue.items.len) {
        const scc_idx = queue.items[queue_head];
        queue_head += 1;
        scc_order.append(allocator, scc_idx) catch {
            return ResolverError.OutOfMemory;
        };

        for (scc_adj[scc_idx].items) |to_scc| {
            scc_in_degree[to_scc] -= 1;
            if (scc_in_degree[to_scc] == 0) {
                queue.append(allocator, to_scc) catch {
                    return ResolverError.OutOfMemory;
                };
            }
        }
    }

    var result = std.StringHashMap(usize).init(allocator);
    errdefer result.deinit();

    // Reverse topological order so dependencies install before dependents.
    var install_order: usize = 0;
    var order_idx: usize = scc_order.items.len;
    while (order_idx > 0) {
        order_idx -= 1;
        const scc_idx = scc_order.items[order_idx];
        for (sccs[scc_idx]) |pkg_key| {
            result.put(pkg_key, install_order) catch {
                return ResolverError.OutOfMemory;
            };
            install_order += 1;
        }
    }

    return result;
}

const Candidate = struct {
    pkg: package.Package,
    repocache: *RepoCache,
    pkg_name: []const u8,
    priority: u8,

    fn deinit(self: *Candidate) void {
        self.pkg.deinit();
    }
};

const CandidateDecision = struct {
    label: []const u8,
    reason: []const u8,

    fn deinit(self: *CandidateDecision, allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.reason);
    }
};

/// What resolving one candidate added to the graph, so that it can be undone.
/// A candidate that resolves hands its record to the one that needed it,
/// which may still fail and must then undo both.
const GraphTxn = struct {
    allocator: std.mem.Allocator,
    added_nodes: std.ArrayList([]const u8),
    added_edges: std.ArrayList(struct { from: []const u8, to: []const u8 }),
    added_requirement_keys: std.ArrayList([]const u8),

    fn init(allocator: std.mem.Allocator) GraphTxn {
        return .{
            .allocator = allocator,
            .added_nodes = .empty,
            .added_edges = .empty,
            .added_requirement_keys = .empty,
        };
    }

    fn deinit(self: *GraphTxn) void {
        self.added_nodes.deinit(self.allocator);
        self.added_edges.deinit(self.allocator);
        self.added_requirement_keys.deinit(self.allocator);
    }

    fn recordNode(self: *GraphTxn, key: []const u8) ResolverError!void {
        self.added_nodes.append(self.allocator, key) catch {
            return ResolverError.OutOfMemory;
        };
    }

    fn recordEdge(self: *GraphTxn, from: []const u8, to: []const u8) ResolverError!void {
        self.added_edges.append(self.allocator, .{ .from = from, .to = to }) catch {
            return ResolverError.OutOfMemory;
        };
    }

    /// Make room for one `recordRequirementKey`, which then cannot fail.
    fn reserveRequirementKey(self: *GraphTxn) ResolverError!void {
        self.added_requirement_keys.ensureUnusedCapacity(self.allocator, 1) catch {
            return ResolverError.OutOfMemory;
        };
    }

    fn recordRequirementKey(self: *GraphTxn, key: []const u8) void {
        self.added_requirement_keys.appendAssumeCapacity(key);
    }

    /// Take over everything `nested` recorded. On failure nothing has moved,
    /// so `nested` can still be rolled back.
    fn absorb(self: *GraphTxn, nested: *GraphTxn) ResolverError!void {
        self.added_nodes.ensureUnusedCapacity(self.allocator, nested.added_nodes.items.len) catch return ResolverError.OutOfMemory;
        self.added_edges.ensureUnusedCapacity(self.allocator, nested.added_edges.items.len) catch return ResolverError.OutOfMemory;
        self.added_requirement_keys.ensureUnusedCapacity(self.allocator, nested.added_requirement_keys.items.len) catch return ResolverError.OutOfMemory;

        self.added_nodes.appendSliceAssumeCapacity(nested.added_nodes.items);
        self.added_edges.appendSliceAssumeCapacity(nested.added_edges.items);
        self.added_requirement_keys.appendSliceAssumeCapacity(nested.added_requirement_keys.items);

        nested.added_nodes.clearRetainingCapacity();
        nested.added_edges.clearRetainingCapacity();
        nested.added_requirement_keys.clearRetainingCapacity();
    }

    fn rollback(self: *GraphTxn, graph: *DependencyGraph, resolved_requirements: *std.StringHashMap([]const u8)) void {
        var requirement_idx = self.added_requirement_keys.items.len;
        while (requirement_idx > 0) {
            requirement_idx -= 1;
            const requirement_key = self.added_requirement_keys.items[requirement_idx];
            if (resolved_requirements.fetchRemove(requirement_key)) |entry| {
                self.allocator.free(entry.key);
            }
        }

        var edge_idx = self.added_edges.items.len;
        while (edge_idx > 0) {
            edge_idx -= 1;
            const edge = self.added_edges.items[edge_idx];
            removeEdge(graph, edge.from, edge.to);
        }

        var node_idx = self.added_nodes.items.len;
        while (node_idx > 0) {
            node_idx -= 1;
            const key = self.added_nodes.items[node_idx];
            removeNode(graph, key);
        }
    }
};

fn deinitResolvedRequirements(resolved_requirements: *std.StringHashMap([]const u8), allocator: std.mem.Allocator) void {
    var iter = resolved_requirements.keyIterator();
    while (iter.next()) |key| {
        allocator.free(key.*);
    }
    resolved_requirements.deinit();
}

fn lookupResolvedRequirement(
    graph: *DependencyGraph,
    resolved_requirements: *std.StringHashMap([]const u8),
    requirement_label: []const u8,
    allocator: std.mem.Allocator,
) ?[]const u8 {
    const dep_key = resolved_requirements.get(requirement_label) orelse return null;
    if (graph.nodes.contains(dep_key)) {
        return dep_key;
    }

    if (resolved_requirements.fetchRemove(requirement_label)) |entry| {
        allocator.free(entry.key);
    }
    return null;
}

fn cacheResolvedRequirement(
    resolved_requirements: *std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,
    requirement_label: []const u8,
    dep_key: []const u8,
    txn: ?*GraphTxn,
) ResolverError!void {
    if (resolved_requirements.getPtr(requirement_label)) |existing| {
        existing.* = dep_key;
        return;
    }

    // Once the map owns the key nothing may fail, or it would be freed twice.
    if (txn) |active_txn| try active_txn.reserveRequirementKey();

    const key_copy = allocator.dupe(u8, requirement_label) catch {
        return ResolverError.OutOfMemory;
    };
    errdefer allocator.free(key_copy);

    resolved_requirements.put(key_copy, dep_key) catch {
        return ResolverError.OutOfMemory;
    };

    if (txn) |active_txn| active_txn.recordRequirementKey(key_copy);
}

fn packageProvidesRequirementResource(pkg: *const package.Package, requirement_name: []const u8) bool {
    if (pkg.name) |pkg_name| {
        if (std.mem.eql(u8, pkg_name, requirement_name)) return true;
    }

    const bare_requirement = std.mem.indexOfScalar(u8, requirement_name, '/') == null;
    for (pkg.provisions.items) |prov| {
        if (std.mem.eql(u8, prov.resource, requirement_name)) return true;
        if (bare_requirement and prov.prov_type == .bin) {
            if (std.mem.eql(u8, std.fs.path.basename(prov.resource), requirement_name)) return true;
        }
    }

    return false;
}

fn packageMatchesRequirement(ctx: *Context, pkg: *const package.Package, requirement: Requirement) ResolverError!bool {
    if (!packageProvidesRequirementResource(pkg, requirement.name)) return false;
    if (requirement.content_hash) |hash| {
        return pkg.content_hash.len > 0 and std.mem.eql(u8, pkg.content_hash, hash);
    }
    if (requirement.constraint_expr) |expr| {
        return satisfiesConstraint(ctx, pkg, requirement.name, expr);
    }
    return true;
}

/// Whether `pkg` has a version that `expr`, a constraint on `requirement_name`,
/// allows. Fails, saying which, when one of the two is malformed.
fn satisfiesConstraint(ctx: *Context, pkg: *const package.Package, requirement_name: []const u8, expr: []const u8) ResolverError!bool {
    const listed = RepoDB.listed(pkg);
    return version_constraint.matchesConstraintExpr(expr, listed.version, listed.release) catch |err| switch (err) {
        error.InvalidConstraint => ctx.failFmt(ResolverError.InvalidInput, requirement_name, "not a valid version constraint: {s}", .{expr}),
        error.InvalidVersion => ctx.failFmt(ResolverError.InvalidInput, listed.name, RepoDB.malformed_version, .{listed.version}),
    };
}

fn lookupSatisfiedGraphNode(
    ctx: *Context,
    graph: *DependencyGraph,
    requirement: Requirement,
) ResolverError!?[]const u8 {
    var matched: ?[]const u8 = null;
    var iter = graph.nodes.iterator();
    while (iter.next()) |entry| {
        const node = entry.value_ptr;
        if (node.pkg == null) continue;
        if (!try packageMatchesRequirement(ctx, &node.pkg.?, requirement)) continue;
        if (matched) |existing| {
            if (!std.mem.eql(u8, existing, node.pkg_key)) return null;
        } else {
            matched = node.pkg_key;
        }
    }
    return matched;
}

fn removeNode(graph: *DependencyGraph, key: []const u8) void {
    if (graph.nodes.fetchRemove(key)) |entry| {
        var node = entry.value;
        node.deinit(graph.allocator);
    }
}

fn removeEdge(graph: *DependencyGraph, from: []const u8, to: []const u8) void {
    var node = graph.nodes.getPtr(from) orelse return;
    var idx: usize = 0;
    while (idx < node.dependencies.items.len) {
        if (std.mem.eql(u8, node.dependencies.items[idx], to)) {
            const removed = node.dependencies.swapRemove(idx);
            graph.allocator.free(removed);
            return;
        }
        idx += 1;
    }
}

/// Compare candidates for sorting (higher priority first)
pub fn currentTargetArch() []const u8 {
    return @tagName(builtin.target.cpu.arch);
}

fn packageMatchesTargetArch(pkg: *const package.Package, target_arch: []const u8) bool {
    const pkg_arch = pkg.arch orelse return false;
    return std.mem.eql(u8, pkg_arch, target_arch) or std.mem.eql(u8, pkg_arch, "any");
}

fn candidateArchRank(candidate: Candidate, target_arch: []const u8) u8 {
    const pkg_arch = candidate.pkg.arch orelse return 2;
    if (std.mem.eql(u8, pkg_arch, target_arch)) return 0;
    if (std.mem.eql(u8, pkg_arch, "any")) return 1;
    return 2;
}

fn compareCandidates(target_arch: []const u8, a: Candidate, b: Candidate) bool {
    const version_mod = @import("version.zig");

    // 1. Compare versions and releases together — but only when the candidates
    //    represent the same package. Comparing versions across different
    //    packages (e.g. two different providers of the same soname) is not
    //    meaningful: "26.0.3" vs "1.7.0" says nothing about which package is
    //    the better provider. When names differ, we skip straight to the
    //    repo-priority tiebreaker so that the priority ordering (and the
    //    ambiguity check downstream) can decide correctly.
    const same_name = std.mem.eql(u8, a.pkg.name.?, b.pkg.name.?);
    if (same_name) {
        const ver_cmp = version_mod.comparePackageVersions(
            a.pkg.version.?,
            a.pkg.release.?,
            b.pkg.version.?,
            b.pkg.release.?,
        ) catch return false;
        if (ver_cmp == .greater) return true; // a > b, a should come first
        if (ver_cmp == .less) return false; // a < b, b should come first
    }

    // 2. Compare repo priority (lower number = higher priority)
    if (a.priority < b.priority) return true; // Lower priority number is better
    if (a.priority > b.priority) return false;

    // 3. Prefer an exact target-arch package over "any" when all else is tied.
    const a_arch_rank = candidateArchRank(a, target_arch);
    const b_arch_rank = candidateArchRank(b, target_arch);
    if (a_arch_rank < b_arch_rank) return true;
    if (a_arch_rank > b_arch_rank) return false;

    return false; // Equal
}

fn sameRank(target_arch: []const u8, a: Candidate, b: Candidate) bool {
    const version_mod = @import("version.zig");
    // Different package names providing the same requirement are "same rank"
    // when their repo priority and arch match — that's a genuine ambiguity
    // the resolver should flag rather than silently pick one via arbitrary
    // sort order. For same-named candidates we additionally require identical
    // version/release before treating them as tied.
    if (!std.mem.eql(u8, a.pkg.name.?, b.pkg.name.?)) {
        return a.priority == b.priority and candidateArchRank(a, target_arch) == candidateArchRank(b, target_arch);
    }
    const ver_cmp = version_mod.comparePackageVersions(
        a.pkg.version.?,
        a.pkg.release.?,
        b.pkg.version.?,
        b.pkg.release.?,
    ) catch return false;
    if (ver_cmp != .equal) return false;
    return a.priority == b.priority and candidateArchRank(a, target_arch) == candidateArchRank(b, target_arch);
}

fn matchesPin(pin_info: *const pin.Info, candidate: Candidate) bool {
    const components = store.parseStorePath(pin_info.store_path) catch {
        return false;
    };
    if (!std.mem.eql(u8, components.name, candidate.pkg.name.?)) return false;
    if (!std.mem.eql(u8, components.version, candidate.pkg.version.?)) return false;
    if (candidate.pkg.content_hash.len == 64 and !std.mem.eql(u8, components.content_hash, candidate.pkg.content_hash)) {
        return false;
    }
    return true;
}

fn formatCandidateLabel(allocator: std.mem.Allocator, candidate: Candidate) ResolverError![]const u8 {
    return allocator.print("{s}-{s}-{d} ({s}, repo {s}, priority {d})", .{
        candidate.pkg.name.?,
        candidate.pkg.version.?,
        candidate.pkg.release.?,
        candidate.pkg.arch.?,
        candidate.repocache.name,
        candidate.priority,
    }) catch {
        return ResolverError.OutOfMemory;
    };
}

fn formatResolutionFailure(
    ctx: *Context,
    requirement: []const u8,
    decisions: []const CandidateDecision,
) ResolverError!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(ctx.allocator);

    var out_buf: std.Io.Writer.Allocating = .fromArrayList(ctx.allocator, &buf);
    const out = &out_buf.writer;
    out.print("resolution failed for '{s}': ", .{requirement}) catch return ResolverError.OutOfMemory;

    for (decisions, 0..) |decision, idx| {
        if (idx > 0) out.writeAll("; ") catch return ResolverError.OutOfMemory;
        out.print("{s} rejected: {s}", .{ decision.label, decision.reason }) catch return ResolverError.OutOfMemory;
    }

    buf = out_buf.toArrayList();
    const msg = try buf.toOwnedSlice(ctx.allocator);
    errdefer ctx.allocator.free(msg);
    ctx.setDiagnosticContext(requirement, msg);
    ctx.allocator.free(msg);
}

fn formatAmbiguity(
    ctx: *Context,
    requirement: []const u8,
    candidates: []const Candidate,
) ResolverError!void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(ctx.allocator);

    var out_buf: std.Io.Writer.Allocating = .fromArrayList(ctx.allocator, &buf);
    const out = &out_buf.writer;
    out.print("ambiguous providers for '{s}' (same version/release/priority): ", .{requirement}) catch return ResolverError.OutOfMemory;
    for (candidates, 0..) |candidate, idx| {
        const label = try formatCandidateLabel(ctx.allocator, candidate);
        defer ctx.allocator.free(label);
        if (idx > 0) out.writeAll("; ") catch return ResolverError.OutOfMemory;
        out.print("{s}", .{label}) catch return ResolverError.OutOfMemory;
    }

    buf = out_buf.toArrayList();
    const msg = try buf.toOwnedSlice(ctx.allocator);
    errdefer ctx.allocator.free(msg);
    ctx.setDiagnosticContext(requirement, msg);
    ctx.allocator.free(msg);
}

fn appendDecision(
    allocator: std.mem.Allocator,
    decisions: *std.ArrayList(CandidateDecision),
    label: []const u8,
    reason: []const u8,
) ResolverError!void {
    const label_copy = allocator.dupe(u8, label) catch {
        allocator.free(reason);
        return ResolverError.OutOfMemory;
    };
    decisions.append(allocator, .{ .label = label_copy, .reason = reason }) catch {
        allocator.free(label_copy);
        allocator.free(reason);
        return ResolverError.OutOfMemory;
    };
}

fn formatDependencyFailureReason(
    allocator: std.mem.Allocator,
    dep_name: []const u8,
    err: anyerror,
    dep_diag: errors.DiagnosticContext,
) ResolverError![]const u8 {
    return blk: {
        if (dep_diag.details) |details| {
            break :blk allocator.print("dependency '{s}' failed: {s} - {s}", .{
                dep_name,
                @errorName(err),
                details,
            });
        }
        if (dep_diag.subject) |subject| {
            if (!std.mem.eql(u8, subject, dep_name)) {
                break :blk allocator.print("dependency '{s}' failed: {s} (while resolving {s})", .{
                    dep_name,
                    @errorName(err),
                    subject,
                });
            }
        }
        break :blk allocator.print("dependency '{s}' failed: {s}", .{
            dep_name,
            @errorName(err),
        });
    } catch {
        return ResolverError.OutOfMemory;
    };
}

/// Reports that `repocache` could not be asked about `pkg_name`, keeping the
/// repository database's own record of why when it left one. CorruptData
/// means the database could not be read; an entry that was read but makes no
/// sense is a FileSystem error, and rules out only the package it is for.
fn lookupFailure(ctx: *Context, repocache: *const RepoCache, pkg_name: []const u8, comptime what: []const u8, err: anyerror) ResolverError {
    const failure = switch (err) {
        error.OutOfMemory => return ResolverError.OutOfMemory,
        error.CorruptData => ResolverError.CorruptData,
        else => ResolverError.FileSystem,
    };
    if (ctx.diagnostic_context) |record| {
        if (record.err != null and record.explains(err)) {
            return ctx.addContext(ctx.remap(err, failure), "looking up {s} in repository '{s}'", .{ pkg_name, repocache.name });
        }
    }
    return ctx.failFmt(failure, pkg_name, "repository '{s}' " ++ what ++ " failed: {s}", .{ repocache.name, @errorName(err) });
}

/// Collect all candidates for a package from all repositories
fn collectCandidates(
    ctx: *Context,
    pkg_name: []const u8,
    repocaches: []*RepoCache,
    target_arch: []const u8,
    allocator: std.mem.Allocator,
) !std.ArrayList(Candidate) {
    var candidates: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (candidates.items) |*c| {
            c.deinit();
        }
        candidates.deinit(allocator);
    }

    for (repocaches) |repocache| {
        if (repocache.repository) |repo| {
            // Try by name first
            if (repo.db.getPackagesByName(allocator, pkg_name)) |pkgs| {
                var packages = pkgs;
                var appended_by_name = false;
                defer {
                    for (packages.items) |*pkg| pkg.deinit();
                    packages.deinit(allocator);
                }
                for (packages.items) |*pkg| {
                    if (!packageMatchesTargetArch(pkg, target_arch)) continue;
                    try candidates.append(allocator, .{
                        .pkg = pkg.*,
                        .repocache = repocache,
                        .pkg_name = pkg.name.?,
                        .priority = repocache.priority,
                    });
                    pkg.* = package.Package.init(ctx);
                    appended_by_name = true;
                }
                if (appended_by_name) continue;
            } else |err| switch (err) {
                error.PackageNotFound => {},
                else => return lookupFailure(ctx, repocache, pkg_name, "candidate lookup by name", err),
            }

            // Try by provision
            if (repo.db.getPackagesByProvision(allocator, pkg_name)) |pkgs| {
                var packages = pkgs;
                var appended_by_provision = false;
                defer {
                    for (packages.items) |*pkg| pkg.deinit();
                    packages.deinit(allocator);
                }
                for (packages.items) |*pkg| {
                    if (!packageMatchesTargetArch(pkg, target_arch)) continue;
                    try candidates.append(allocator, .{
                        .pkg = pkg.*,
                        .repocache = repocache,
                        .pkg_name = pkg.name.?,
                        .priority = repocache.priority,
                    });
                    pkg.* = package.Package.init(ctx);
                    appended_by_provision = true;
                }
                if (appended_by_provision) continue;
            } else |err| switch (err) {
                error.PackageNotFound => {},
                else => return lookupFailure(ctx, repocache, pkg_name, "candidate lookup by provision", err),
            }

            // Try by bin provision basename match (e.g., "python3" -> "/usr/bin/python3")
            // Only for bare names without path separators
            if (std.mem.indexOfScalar(u8, pkg_name, '/') == null) {
                if (repo.db.getPackagesByBinBasename(allocator, pkg_name)) |pkgs| {
                    var packages = pkgs;
                    defer {
                        for (packages.items) |*pkg| pkg.deinit();
                        packages.deinit(allocator);
                    }
                    for (packages.items) |*pkg| {
                        if (!packageMatchesTargetArch(pkg, target_arch)) continue;
                        try candidates.append(allocator, .{
                            .pkg = pkg.*,
                            .repocache = repocache,
                            .pkg_name = pkg.name.?,
                            .priority = repocache.priority,
                        });
                        pkg.* = package.Package.init(ctx);
                    }
                } else |err| switch (err) {
                    error.PackageNotFound => {},
                    else => return lookupFailure(ctx, repocache, pkg_name, "candidate lookup by bin basename", err),
                }
            }
        }
    }

    return candidates;
}

/// The content-hash locks a candidate must satisfy: the requirement's own
/// lock, and any lock on the candidate's package name. The second matters
/// when a dependency names a provision (a soname, say) that a locked package
/// supplies: the requirement's name is not the locked one, but the package
/// that would be selected is.
const LockFilter = struct {
    graph: *const DependencyGraph,
    requirement_hash: ?[]const u8,

    fn admits(self: LockFilter, candidate: Candidate) bool {
        return self.rejection(candidate) == null;
    }

    /// Why the locks rule `candidate` out, or null if they admit it.
    fn rejection(self: LockFilter, candidate: Candidate) ?[]const u8 {
        if (self.requirement_hash) |hash| {
            if (!std.mem.eql(u8, candidate.pkg.content_hash, hash)) return "not the requested content hash";
        }
        if (self.graph.lockedHash(candidate.pkg.name.?)) |hash| {
            if (!std.mem.eql(u8, candidate.pkg.content_hash, hash)) return "the profile locks this package to a different artifact";
        }
        return null;
    }
};

fn collectAndRankCandidates(
    ctx: *Context,
    pkg_name: []const u8,
    repocaches: []*RepoCache,
    target_arch: []const u8,
    allocator: std.mem.Allocator,
    enforce_unique_top_rank: bool,
    locks: ?LockFilter,
    maybe_pin: ?*const pin.Info,
) ResolverError!std.ArrayList(Candidate) {
    var candidates = try collectCandidates(ctx, pkg_name, repocaches, target_arch, allocator);
    errdefer {
        for (candidates.items) |*c| {
            c.deinit();
        }
        candidates.deinit(allocator);
    }

    if (candidates.items.len == 0) {
        return ctx.fail(ResolverError.PackageNotFound, pkg_name, null);
    }

    // Versions that cannot be compared have no order, and sorting them anyway
    // could put an old one first. What the locks or the pin exclude does not
    // matter.
    for (candidates.items, 0..) |a, i| {
        if (locks) |filter| if (!filter.admits(a)) continue;
        if (maybe_pin) |pin_info| if (!matchesPin(pin_info, a)) continue;
        for (candidates.items[i + 1 ..]) |b| {
            if (locks) |filter| if (!filter.admits(b)) continue;
            if (maybe_pin) |pin_info| if (!matchesPin(pin_info, b)) continue;
            if (!std.mem.eql(u8, a.pkg.name.?, b.pkg.name.?)) continue;
            _ = try a.repocache.repository.?.db.isNewer(RepoDB.listed(&a.pkg), RepoDB.listed(&b.pkg));
        }
    }

    // Sort candidates by version, release, and priority, with the ones the
    // locks admit first: two artifacts of the same rank are ambiguous only
    // if a lock does not already name one of them.
    const sort_ctx = struct {
        target_arch: []const u8,
        locks: ?LockFilter,

        fn lessThan(ctx2: @This(), a: Candidate, b: Candidate) bool {
            if (ctx2.locks) |filter| {
                const a_admitted = filter.admits(a);
                if (a_admitted != filter.admits(b)) return a_admitted;
            }
            return compareCandidates(ctx2.target_arch, a, b);
        }
    }{ .target_arch = target_arch, .locks = locks };
    std.mem.sort(Candidate, candidates.items, sort_ctx, @TypeOf(sort_ctx).lessThan);

    if (enforce_unique_top_rank and candidates.items.len > 1) {
        var tied: usize = 1;
        while (tied < candidates.items.len) : (tied += 1) {
            if (locks) |filter| {
                if (!filter.admits(candidates.items[tied])) break;
            }
            if (!sameRank(target_arch, candidates.items[0], candidates.items[tied])) break;
        }
        if (tied > 1) {
            try formatAmbiguity(ctx, pkg_name, candidates.items[0..tied]);
            return ResolverError.ConflictingProvisions;
        }
    }

    return candidates;
}

fn loadPreferredCandidate(
    ctx: *Context,
    preferred: PreferredSelection,
    repocaches: []*RepoCache,
    target_arch: []const u8,
) ResolverError!?Candidate {
    if (!std.mem.eql(u8, preferred.arch, target_arch) and !std.mem.eql(u8, preferred.arch, "any")) {
        return null;
    }

    var best: ?Candidate = null;
    errdefer if (best) |*candidate| candidate.deinit();

    for (repocaches) |repocache| {
        if (repocache.repository) |repo| {
            var pkg = repo.db.getPackageExact(
                preferred.name,
                preferred.version,
                preferred.release,
                preferred.arch,
            ) catch |err| switch (err) {
                error.PackageNotFound => continue,
                else => return lookupFailure(ctx, repocache, preferred.name, "exact preferred lookup", err),
            };

            if (!std.mem.eql(u8, pkg.content_hash, preferred.content_hash)) {
                pkg.deinit();
                continue;
            }

            if (best) |*current_best| {
                if (repocache.priority < current_best.priority) {
                    current_best.deinit();
                    current_best.* = .{
                        .pkg = pkg,
                        .repocache = repocache,
                        .pkg_name = pkg.name.?,
                        .priority = repocache.priority,
                    };
                } else {
                    pkg.deinit();
                }
            } else {
                best = .{
                    .pkg = pkg,
                    .repocache = repocache,
                    .pkg_name = pkg.name.?,
                    .priority = repocache.priority,
                };
            }
        }
    }

    return best;
}

fn collectPreferredCandidates(
    ctx: *Context,
    requirement_name: []const u8,
    repocaches: []*RepoCache,
    preferred_selections: []const PreferredSelection,
    target_arch: []const u8,
    allocator: std.mem.Allocator,
) ResolverError!std.ArrayList(Candidate) {
    var candidates: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (candidates.items) |*candidate| candidate.deinit();
        candidates.deinit(allocator);
    }

    for (preferred_selections) |preferred| {
        var candidate = (try loadPreferredCandidate(ctx, preferred, repocaches, target_arch)) orelse continue;
        if (packageProvidesRequirementResource(&candidate.pkg, requirement_name)) {
            try candidates.append(allocator, candidate);
        } else {
            candidate.deinit();
        }
    }

    if (candidates.items.len > 1) {
        const sort_ctx = struct {
            target_arch: []const u8,

            fn lessThan(ctx2: @This(), a: Candidate, b: Candidate) bool {
                return compareCandidates(ctx2.target_arch, a, b);
            }
        }{ .target_arch = target_arch };
        std.mem.sort(Candidate, candidates.items, sort_ctx, @TypeOf(sort_ctx).lessThan);
    }

    return candidates;
}

fn resolvePinForRequirement(
    pkg_name: []const u8,
    pins: []const pin.Info,
) ?*const pin.Info {
    for (pins) |*pin_info| {
        if (std.mem.eql(u8, pin_info.package_name, pkg_name)) {
            return pin_info;
        }
    }

    return null;
}

fn ensureCandidateMatchesPin(
    allocator: std.mem.Allocator,
    maybe_pin: ?*const pin.Info,
    candidate: Candidate,
    candidate_label: []const u8,
    decisions: *std.ArrayList(CandidateDecision),
) ResolverError!bool {
    const pin_info = maybe_pin orelse return true;
    if (matchesPin(pin_info, candidate)) return true;

    const reason = allocator.print("pin requires {s}-{s} from {s}", .{
        pin_info.package_name,
        pin_info.package_version,
        pin_info.store_path,
    }) catch {
        return ResolverError.OutOfMemory;
    };
    try appendDecision(allocator, decisions, candidate_label, reason);
    return false;
}

fn tryResolveCandidate(
    ctx: *Context,
    graph: *DependencyGraph,
    resolved_requirements: *std.StringHashMap([]const u8),
    repocaches: []*RepoCache,
    pins: []const pin.Info,
    preferred_selections: []const PreferredSelection,
    allocator: std.mem.Allocator,
    candidate: *Candidate,
    candidate_label: []const u8,
    decisions: *std.ArrayList(CandidateDecision),
    depth: usize,
    parent_txn: ?*GraphTxn,
) ResolverError!?[]const u8 {
    const pkg_key = allocator.print("{s}|{s}|{d}|{s}", .{
        candidate.pkg.name.?,
        candidate.pkg.version.?,
        candidate.pkg.release.?,
        candidate.pkg.arch.?,
    }) catch {
        return ResolverError.OutOfMemory;
    };
    defer allocator.free(pkg_key);

    if (graph.nodes.contains(pkg_key)) {
        const existing = graph.nodes.getPtr(pkg_key) orelse return ResolverError.PackageNotFound;
        // The same name, version, release and arch can come from two
        // repositories as different artifacts; a lock names only one.
        if (graph.lockedHash(candidate.pkg.name.?)) |hash| {
            const existing_hash = if (existing.pkg) |pkg| pkg.content_hash else "";
            if (!std.mem.eql(u8, existing_hash, hash)) {
                const reason = allocator.dupe(u8, "already selected as a different artifact than the locked one") catch return ResolverError.OutOfMemory;
                try appendDecision(allocator, decisions, candidate_label, reason);
                return null;
            }
        }
        return existing.pkg_key;
    }

    ctx.debug("selected {s}-{s}-{d} from repo {s} (priority {})", .{
        candidate.pkg.name.?,
        candidate.pkg.version.?,
        candidate.pkg.release.?,
        candidate.repocache.name,
        candidate.priority,
    });

    var txn = GraphTxn.init(allocator);
    defer txn.deinit();
    errdefer txn.rollback(graph, resolved_requirements);

    const admitted_key = try admitCandidateNode(ctx, graph, candidate, pkg_key, &txn);

    var candidate_failed = false;
    try resolveCandidateDependencies(
        ctx,
        graph,
        resolved_requirements,
        repocaches,
        pins,
        preferred_selections,
        allocator,
        admitted_key,
        candidate.pkg_name,
        candidate_label,
        decisions,
        &txn,
        &candidate_failed,
        depth,
    );

    if (candidate_failed) {
        txn.rollback(graph, resolved_requirements);
        return null;
    }

    if (parent_txn) |parent| try parent.absorb(&txn);
    return admitted_key;
}

fn admitCandidateNode(
    ctx: *Context,
    graph: *DependencyGraph,
    candidate: *Candidate,
    pkg_key: []const u8,
    txn: *GraphTxn,
) ResolverError![]const u8 {
    const pkg = candidate.pkg;
    const repocache = candidate.repocache;
    candidate.pkg = package.Package.init(ctx);

    try graph.addNode(pkg_key, pkg, repocache);
    const admitted_key = (graph.nodes.getPtr(pkg_key) orelse return ResolverError.PackageNotFound).pkg_key;
    try txn.recordNode(admitted_key);
    return admitted_key;
}

fn resolveCandidateDependencies(
    ctx: *Context,
    graph: *DependencyGraph,
    resolved_requirements: *std.StringHashMap([]const u8),
    repocaches: []*RepoCache,
    pins: []const pin.Info,
    preferred_selections: []const PreferredSelection,
    allocator: std.mem.Allocator,
    from_pkg_key: []const u8,
    pkg_name: []const u8,
    candidate_label: []const u8,
    decisions: *std.ArrayList(CandidateDecision),
    txn: *GraphTxn,
    candidate_failed: *bool,
    depth: usize,
) ResolverError!void {
    const node = graph.nodes.getPtr(from_pkg_key) orelse return ResolverError.PackageNotFound;
    const repocache = node.repocache;
    if (repocache.repository == null) return;
    if (node.pkg == null) {
        return ctx.fail(ResolverError.InvalidInput, from_pkg_key, "resolver missing admitted package metadata");
    }

    const repo = repocache.repository.?;
    const admitted_pkg = node.pkg.?;
    var deps = repo.db.getDependenciesForPackageExact(
        allocator,
        admitted_pkg.name.?,
        admitted_pkg.version.?,
        admitted_pkg.release.?,
        admitted_pkg.arch.?,
    ) catch |err| {
        if (err == error.PackageNotFound) {
            return ctx.fail(ResolverError.PackageNotFound, pkg_name, "dependencies not found");
        }
        return lookupFailure(ctx, repocache, pkg_name, "dependency lookup", err);
    };
    defer {
        for (deps.items) |*dep| {
            dep.deinit(allocator);
        }
        deps.deinit(allocator);
    }

    for (deps.items) |dep| {
        const requirement: Requirement = .{
            .name = dep.target_resource,
            .constraint_expr = dep.version_constraint,
        };
        const dep_key = resolveRequirement(ctx, graph, resolved_requirements, repocaches, pins, preferred_selections, requirement, allocator, depth + 1, txn) catch |err| {
            // A repository that cannot be read says nothing about this
            // candidate, so it is no reason to try an older one.
            if (err == error.CorruptData or err == error.OutOfMemory) return err;
            // Nor is a malformed version or constraint: the older one would
            // be chosen without a word.
            if (err == error.InvalidInput) return ctx.addContext(err, "resolving the dependencies of {s}", .{candidate_label});
            const dep_diag = ctx.getDiagnosticContext();
            const reason = try formatDependencyFailureReason(allocator, requirement.name, err, dep_diag);
            try appendDecision(allocator, decisions, candidate_label, reason);
            candidate_failed.* = true;
            break;
        };

        if (candidate_failed.*) break;

        const added = try graph.addEdge(from_pkg_key, dep_key);
        if (added) {
            try txn.recordEdge(from_pkg_key, dep_key);
        }
    }
}

fn finalizeResolutionFailure(
    ctx: *Context,
    requirement_label: []const u8,
    decisions: []const CandidateDecision,
) ResolverError![]const u8 {
    if (decisions.len > 0) {
        try formatResolutionFailure(ctx, requirement_label, decisions);
    }
    return ResolverError.UnsatisfiableDependencies;
}

fn resolveRequirement(
    ctx: *Context,
    graph: *DependencyGraph,
    resolved_requirements: *std.StringHashMap([]const u8),
    repocaches: []*RepoCache,
    pins: []const pin.Info,
    preferred_selections: []const PreferredSelection,
    requirement: Requirement,
    allocator: std.mem.Allocator,
    depth: usize,
    txn: ?*GraphTxn,
) ResolverError![]const u8 {
    // The label keys the resolved-requirement cache, so it must say
    // everything that narrows the choice: a locked requirement can never be
    // answered by an earlier unlocked resolution of the same name.
    // A requirement is locked by its own hash or, for a dependency, by a
    // top-level lock on the same name. Its own hash supersedes its version
    // constraint; a dependency's constraint must still hold for the lock.
    const locked_hash = requirement.content_hash orelse graph.lockedHash(requirement.name);
    const locks = LockFilter{ .graph = graph, .requirement_hash = locked_hash };
    const constraint = if (requirement.content_hash == null) requirement.constraint_expr else null;
    const requirement_label = if (requirement.content_hash) |hash|
        allocator.print("{s}@{s}", .{ requirement.name, hash }) catch return ResolverError.OutOfMemory
    else if (requirement.constraint_expr) |expr|
        allocator.print("{s}{s}", .{ requirement.name, expr }) catch return ResolverError.OutOfMemory
    else
        allocator.dupe(u8, requirement.name) catch return ResolverError.OutOfMemory;
    defer allocator.free(requirement_label);

    if (lookupResolvedRequirement(graph, resolved_requirements, requirement_label, allocator)) |resolved| {
        return resolved;
    }

    if (try lookupSatisfiedGraphNode(ctx, graph, requirement)) |resolved| {
        try cacheResolvedRequirement(resolved_requirements, allocator, requirement_label, resolved, txn);
        return resolved;
    }

    if (depth > max_requirement_depth) {
        return ctx.failFmt(
            ResolverError.UnsatisfiableDependencies,
            requirement_label,
            "dependency resolution depth exceeded ({d})",
            .{max_requirement_depth},
        );
    }

    // Check for pin first (highest priority)
    const maybe_pin = resolvePinForRequirement(requirement.name, pins);

    if (maybe_pin) |pin_info| {
        ctx.debug("found pin for {s}: {s}", .{ requirement.name, pin_info.store_path });
    }

    var decisions: std.ArrayList(CandidateDecision) = .empty;
    defer {
        for (decisions.items) |*decision| {
            decision.deinit(allocator);
        }
        decisions.deinit(allocator);
    }

    if (maybe_pin == null and preferred_selections.len > 0) {
        var preferred_candidates = try collectPreferredCandidates(
            ctx,
            requirement.name,
            repocaches,
            preferred_selections,
            currentTargetArch(),
            allocator,
        );
        defer {
            for (preferred_candidates.items) |*candidate| candidate.deinit();
            preferred_candidates.deinit(allocator);
        }

        for (preferred_candidates.items) |*candidate| {
            const candidate_label = try formatCandidateLabel(allocator, candidate.*);
            defer allocator.free(candidate_label);

            // A caller can hold an existing selection while adding or
            // removing unrelated roots. Explicit upgrade operations opt the
            // selected roots back into normal newest-candidate ranking.
            if (preferredAllowsUpgrade(candidate.pkg_name, preferred_selections)) skip_preferred: {
                var all_candidates = collectAndRankCandidates(
                    ctx,
                    candidate.pkg_name,
                    repocaches,
                    currentTargetArch(),
                    allocator,
                    false,
                    locks,
                    null,
                ) catch |err| switch (err) {
                    error.CorruptData, error.InvalidInput, error.OutOfMemory => return err,
                    else => break :skip_preferred,
                };
                defer {
                    for (all_candidates.items) |*c| c.deinit();
                    all_candidates.deinit(allocator);
                }
                if (all_candidates.items.len > 0 and
                    compareCandidates(currentTargetArch(), all_candidates.items[0], candidate.*))
                {
                    const reason = allocator.print("newer version available: {s}-{s}-{d}", .{
                        all_candidates.items[0].pkg.name.?,
                        all_candidates.items[0].pkg.version.?,
                        all_candidates.items[0].pkg.release.?,
                    }) catch return ResolverError.OutOfMemory;
                    try appendDecision(allocator, &decisions, candidate_label, reason);
                    continue;
                }
            }

            // A content hash names the exact artifact and supersedes any
            // version constraint.
            if (locks.rejection(candidate.*)) |why| {
                const reason = allocator.dupe(u8, why) catch return ResolverError.OutOfMemory;
                try appendDecision(allocator, &decisions, candidate_label, reason);
                continue;
            }
            if (constraint) |expr| {
                if (!try satisfiesConstraint(ctx, &candidate.pkg, requirement.name, expr)) continue;
            }

            const resolved = try tryResolveCandidate(
                ctx,
                graph,
                resolved_requirements,
                repocaches,
                pins,
                preferred_selections,
                allocator,
                candidate,
                candidate_label,
                &decisions,
                depth,
                txn,
            );
            if (resolved == null) continue;
            try cacheResolvedRequirement(resolved_requirements, allocator, requirement_label, resolved.?, txn);
            return resolved.?;
        }
    }

    // Collect and rank candidates from all repositories
    var candidates = try collectAndRankCandidates(
        ctx,
        requirement.name,
        repocaches,
        currentTargetArch(),
        allocator,
        maybe_pin == null,
        locks,
        maybe_pin,
    );
    defer {
        for (candidates.items) |*c| {
            c.deinit();
        }
        candidates.deinit(allocator);
    }

    // Try candidates in order (limited backtracking)
    for (candidates.items) |*candidate| {
        const candidate_label = try formatCandidateLabel(allocator, candidate.*);
        defer allocator.free(candidate_label);

        // A content hash names the exact artifact and supersedes any
        // version constraint.
        if (locks.rejection(candidate.*)) |why| {
            const reason = allocator.dupe(u8, why) catch return ResolverError.OutOfMemory;
            try appendDecision(allocator, &decisions, candidate_label, reason);
            continue;
        }
        if (!try ensureCandidateMatchesPin(allocator, maybe_pin, candidate.*, candidate_label, &decisions)) continue;
        if (constraint) |expr| {
            if (!try satisfiesConstraint(ctx, &candidate.pkg, requirement.name, expr)) {
                const reason = allocator.print("version constraint '{s}' not satisfied", .{expr}) catch {
                    return ResolverError.OutOfMemory;
                };
                try appendDecision(allocator, &decisions, candidate_label, reason);
                continue;
            }
        }

        const resolved = try tryResolveCandidate(
            ctx,
            graph,
            resolved_requirements,
            repocaches,
            pins,
            preferred_selections,
            allocator,
            candidate,
            candidate_label,
            &decisions,
            depth,
            txn,
        );
        if (resolved == null) {
            continue;
        }
        try cacheResolvedRequirement(resolved_requirements, allocator, requirement_label, resolved.?, txn);
        return resolved.?;
    }

    return finalizeResolutionFailure(ctx, requirement_label, decisions.items);
}

pub fn withRequirements(
    ctx: *Context,
    requirements: []const Requirement,
    repocaches: []*RepoCache,
    preferred_selections: []const PreferredSelection,
    allocator: std.mem.Allocator,
) ResolverError!ResolutionResult {
    const gc_roots_dir = std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "gc-roots" }) catch {
        return ResolverError.OutOfMemory;
    };
    defer allocator.free(gc_roots_dir);

    var graph = DependencyGraph.init(allocator);
    defer graph.deinit();

    var resolved_requirements = std.StringHashMap([]const u8).init(allocator);
    defer deinitResolvedRequirements(&resolved_requirements, allocator);

    var pins = pin.list(ctx, gc_roots_dir) catch |err| {
        return switch (err) {
            error.OutOfMemory => ResolverError.OutOfMemory,
            error.PermissionDenied => ctx.remapOrFail(err, ResolverError.PermissionDenied, gc_roots_dir, "permission denied while listing pins"),
            error.InvalidInput, error.InvalidStorePath => ctx.remapOrFail(err, ResolverError.InvalidInput, gc_roots_dir, "invalid pin metadata"),
            else => ctx.remapOrFail(err, ResolverError.FileSystem, gc_roots_dir, "failed to list pins"),
        };
    };
    defer pins.deinit();

    for (requirements) |requirement| {
        const hash = requirement.content_hash orelse continue;
        const entry = graph.locked_hashes.getOrPut(allocator, requirement.name) catch return ResolverError.OutOfMemory;
        if (entry.found_existing and !std.mem.eql(u8, entry.value_ptr.*, hash)) {
            return ctx.fail(ResolverError.UnsatisfiableDependencies, requirement.name, "locked to two different content hashes");
        }
        entry.value_ptr.* = hash;
    }

    // Locked requirements go first: a dependency on the same package that
    // is resolved later then finds the locked artifact already chosen,
    // instead of choosing the newest one and conflicting with the lock.
    for (requirements) |requirement| {
        if (requirement.content_hash == null) continue;
        _ = try resolveRequirement(ctx, &graph, &resolved_requirements, repocaches, pins.pins.items, preferred_selections, requirement, allocator, 0, null);
    }
    for (requirements) |requirement| {
        if (requirement.content_hash != null) continue;
        _ = try resolveRequirement(ctx, &graph, &resolved_requirements, repocaches, pins.pins.items, preferred_selections, requirement, allocator, 0, null);
    }

    const sccs = try findSCCs(&graph, allocator);
    defer {
        for (sccs) |scc| {
            allocator.free(scc);
        }
        allocator.free(sccs);
    }

    for (sccs) |scc| {
        if (scc.len > 1) {
            if (scc.len > 0) {
                ctx.setDiagnosticContext(scc[0], "circular dependency detected");
            }
            ctx.debug("circular dependency in SCC with {d} packages", .{scc.len});
        }
    }

    var install_orders = try topologicalSort(&graph, sccs, allocator);
    defer install_orders.deinit();

    const packages = allocator.alloc(ResolvedPackage, graph.nodes.count()) catch {
        return ResolverError.OutOfMemory;
    };
    errdefer allocator.free(packages);

    var pkg_to_scc = std.StringHashMap(usize).init(allocator);
    defer pkg_to_scc.deinit();

    for (sccs, 0..) |scc, scc_idx| {
        for (scc) |pkg_key| {
            pkg_to_scc.put(pkg_key, scc_idx) catch {
                return ResolverError.OutOfMemory;
            };
        }
    }

    var idx: usize = 0;
    var iter = graph.nodes.iterator();
    while (iter.next()) |entry| {
        const node = entry.value_ptr;
        const order = install_orders.get(node.pkg_key) orelse 0;
        const scc_id = pkg_to_scc.get(node.pkg_key) orelse 0;

        if (node.pkg == null) {
            return ctx.fail(ResolverError.InvalidInput, node.pkg_key, "resolver lost package ownership");
        }

        // Extract package names from dependency keys (format: "name|version|release|arch")
        const dep_names = allocator.alloc([]const u8, node.dependencies.items.len) catch {
            return ResolverError.OutOfMemory;
        };
        for (node.dependencies.items, 0..) |dep_key, di| {
            const sep = std.mem.indexOfScalar(u8, dep_key, '|') orelse dep_key.len;
            dep_names[di] = allocator.dupe(u8, dep_key[0..sep]) catch {
                return ResolverError.OutOfMemory;
            };
        }

        packages[idx] = .{
            .pkg = node.pkg.?,
            .repocache = node.repocache,
            .install_order = order,
            .scc_id = scc_id,
            .dependency_names = dep_names,
        };
        node.pkg = null;
        idx += 1;
    }

    const result_sccs = allocator.alloc([]usize, sccs.len) catch {
        return ResolverError.OutOfMemory;
    };
    errdefer allocator.free(result_sccs);

    for (sccs, 0..) |_, scc_idx| {
        var scc_indices: std.ArrayList(usize) = .empty;
        defer scc_indices.deinit(allocator);

        for (packages, 0..) |resolved, pkg_idx| {
            if (resolved.scc_id == scc_idx) {
                scc_indices.append(allocator, pkg_idx) catch {
                    return ResolverError.OutOfMemory;
                };
            }
        }

        result_sccs[scc_idx] = allocator.dupe(usize, scc_indices.items) catch {
            return ResolverError.OutOfMemory;
        };
    }

    return ResolutionResult{
        .packages = packages,
        .sccs = result_sccs,
        .allocator = allocator,
    };
}

pub fn resolve(
    ctx: *Context,
    pkg_names: []const []const u8,
    repocaches: []*RepoCache,
    allocator: std.mem.Allocator,
) ResolverError!ResolutionResult {
    var requirements: std.ArrayList(Requirement) = .empty;
    defer requirements.deinit(allocator);

    for (pkg_names) |pkg_name| {
        requirements.append(allocator, .{
            .name = pkg_name,
            .constraint_expr = null,
        }) catch return ResolverError.OutOfMemory;
    }

    return withRequirements(ctx, requirements.items, repocaches, &.{}, allocator);
}

fn initTestRepository(repocache: *RepoCache) !void {
    const Repository = @import("repository.zig").Repository;
    repocache.repository = try Repository.init(repocache.ctx, repocache.cache_dir, false);
}

fn insertTestPackage(ctx: *Context, repo: *RepoCache, name: []const u8, deps: []const []const u8) !void {
    if (repo.repository == null) {
        return ResolverError.FileSystem;
    }
    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, name);
    pkg.version = try ctx.allocator.dupe(u8, "1.0.0");
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, currentTargetArch());
    pkg.signature = try ctx.allocator.dupe(u8, "sig");
    pkg.content_hash = try ctx.allocator.dupe(u8, "hash");
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("a", 64));

    for (deps) |dep_name| {
        try pkg.addDependency(dep_name, try package.DependencyType.fromString("elf-needed"));
    }

    _ = try repo.repository.?.db.insertPackageTransaction(&pkg, null);
}

fn insertVersionedTestPackage(
    ctx: *Context,
    repo: *RepoCache,
    name: []const u8,
    version: []const u8,
    deps: []const package.Dependency,
) !void {
    if (repo.repository == null) {
        return ResolverError.FileSystem;
    }

    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, name);
    pkg.version = try ctx.allocator.dupe(u8, version);
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, currentTargetArch());
    pkg.signature = try ctx.allocator.dupe(u8, "sig");
    pkg.content_hash = try ctx.allocator.print("hash-{s}-{s}", .{ name, version });
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("b", 64));

    for (deps) |dep| {
        const dep_type = dep.getType();
        try pkg.addDependencyWithConstraint(dep.resource, dep_type, dep.version_constraint);
    }

    _ = try repo.repository.?.db.insertPackageTransaction(&pkg, null);
}

fn findInstallOrder(result: *const ResolutionResult, name: []const u8) ?usize {
    for (result.packages) |resolved| {
        if (resolved.pkg.name) |pkg_name| {
            if (std.mem.eql(u8, pkg_name, name)) {
                return resolved.install_order;
            }
        }
    }
    return null;
}

fn alternateTestArch() []const u8 {
    const host_arch = currentTargetArch();
    if (std.mem.eql(u8, host_arch, "x86_64")) return "aarch64";
    return "x86_64";
}

fn sccContainsPackage(result: *const ResolutionResult, scc: []usize, name: []const u8) bool {
    for (scc) |pkg_idx| {
        const pkg_name = result.packages[pkg_idx].pkg.name orelse continue;
        if (std.mem.eql(u8, pkg_name, name)) return true;
    }
    return false;
}

test "resolve linear dependencies" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertTestPackage(ctx, &repocache, "A", &.{"B"});
    try insertTestPackage(ctx, &repocache, "B", &.{"C"});
    try insertTestPackage(ctx, &repocache, "C", &.{});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator);
    defer result.deinit();

    const order_a = findInstallOrder(&result, "A") orelse return error.TestUnexpectedResult;
    const order_b = findInstallOrder(&result, "B") orelse return error.TestUnexpectedResult;
    const order_c = findInstallOrder(&result, "C") orelse return error.TestUnexpectedResult;

    try std.testing.expect(order_c < order_b);
    try std.testing.expect(order_b < order_a);

    for (result.sccs) |scc| {
        try std.testing.expectEqual(@as(usize, 1), scc.len);
    }
}

// Spec #10: Dependency cycles tolerated via SCC
test "resolve detects cycles" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertTestPackage(ctx, &repocache, "A", &.{"B"});
    try insertTestPackage(ctx, &repocache, "B", &.{"A"});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator);
    defer result.deinit();

    var found_cycle = false;
    for (result.sccs) |scc| {
        if (scc.len == 2 and sccContainsPackage(&result, scc, "A") and sccContainsPackage(&result, scc, "B")) {
            found_cycle = true;
            break;
        }
    }
    try std.testing.expect(found_cycle);
}

test "resolve handles duplicate SCC-to-dependency edges deterministically" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    // A and B form an SCC and both depend on C, creating duplicate SCC->SCC edges.
    try insertTestPackage(ctx, &repocache, "A", &.{ "B", "C" });
    try insertTestPackage(ctx, &repocache, "B", &.{ "A", "C" });
    try insertTestPackage(ctx, &repocache, "C", &.{});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator);
    defer result.deinit();

    const order_a = findInstallOrder(&result, "A") orelse return error.TestUnexpectedResult;
    const order_b = findInstallOrder(&result, "B") orelse return error.TestUnexpectedResult;
    const order_c = findInstallOrder(&result, "C") orelse return error.TestUnexpectedResult;

    try std.testing.expect(order_c < order_a);
    try std.testing.expect(order_c < order_b);
}

test "resolve handles disconnected components" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertTestPackage(ctx, &repocache, "A", &.{"B"});
    try insertTestPackage(ctx, &repocache, "B", &.{});
    try insertTestPackage(ctx, &repocache, "X", &.{});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{ "A", "X" }, repocaches[0..], ctx.allocator);
    defer result.deinit();

    try std.testing.expect(findInstallOrder(&result, "A") != null);
    try std.testing.expect(findInstallOrder(&result, "B") != null);
    try std.testing.expect(findInstallOrder(&result, "X") != null);

    const order_a = findInstallOrder(&result, "A") orelse return error.TestUnexpectedResult;
    const order_b = findInstallOrder(&result, "B") orelse return error.TestUnexpectedResult;
    try std.testing.expect(order_b < order_a);
}

// Spec #10: Provision ambiguity = hard error
test "resolve reports ambiguity diagnostics" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    ctx.resetDiagnostics();
    defer ctx.resetDiagnostics();

    const repo_url_a = try ctx.allocator.print("file://{s}/repo-a", .{test_env.path});
    defer ctx.allocator.free(repo_url_a);
    var repo_a = try RepoCache.init(ctx, "repo-a", repo_url_a, &.{}, 100);
    defer repo_a.deinit();
    try initTestRepository(&repo_a);

    const repo_url_b = try ctx.allocator.print("file://{s}/repo-b", .{test_env.path});
    defer ctx.allocator.free(repo_url_b);
    var repo_b = try RepoCache.init(ctx, "repo-b", repo_url_b, &.{}, 100);
    defer repo_b.deinit();
    try initTestRepository(&repo_b);

    try insertTestPackage(ctx, &repo_a, "A", &.{});
    try insertTestPackage(ctx, &repo_b, "A", &.{});

    var repocaches = [_]*RepoCache{ &repo_a, &repo_b };
    try std.testing.expectError(
        ResolverError.ConflictingProvisions,
        resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator),
    );

    const diag = ctx.getDiagnosticContext();
    const details = diag.details orelse return error.TestUnexpectedResult;
    try std.testing.expect(diag.subject != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "ambiguous providers") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "repo-a") != null);
}

// Spec #10: Dependency resolution failure diagnostics
test "resolve reports dependency failure diagnostics" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    ctx.resetDiagnostics();
    defer ctx.resetDiagnostics();

    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertTestPackage(ctx, &repocache, "A", &.{"B"});

    var repocaches = [_]*RepoCache{&repocache};
    try std.testing.expectError(
        ResolverError.UnsatisfiableDependencies,
        resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator),
    );

    const diag = ctx.getDiagnosticContext();
    const details = diag.details orelse return error.TestUnexpectedResult;
    try std.testing.expect(diag.subject != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "resolution failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "dependency 'B' failed") != null);
}

test "resolve surfaces repository lookup corruption diagnostics" {
    const th = @import("test_helpers.zig");
    const c = @import("repodb.zig").c;
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    ctx.resetDiagnostics();
    defer ctx.resetDiagnostics();

    const repo_url = try ctx.allocator.print("file://{s}/repo-corrupt", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-corrupt", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    // Corrupt lookup path by removing the packages table.
    if (repocache.repository) |*repo| {
        var err_msg: [*c]u8 = null;
        const rc = c.sqlite3_exec(repo.db.db, "DROP TABLE packages;", null, null, &err_msg);
        if (err_msg != null) c.sqlite3_free(err_msg);
        try std.testing.expectEqual(c.SQLITE_OK, rc);
    } else {
        return error.TestUnexpectedResult;
    }

    var repocaches = [_]*RepoCache{&repocache};
    try std.testing.expectError(
        ResolverError.CorruptData,
        resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator),
    );

    const diag = ctx.getDiagnosticContext();
    const details = diag.details orelse return error.TestUnexpectedResult;
    try std.testing.expect(diag.subject != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "repo-corrupt") != null);
    try std.testing.expect(std.mem.indexOf(u8, details, "lookup by name failed") != null);
}

// Spec #11: Version wins over repo priority
test "resolve version wins over repo priority" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;

    // Create high-priority repo (priority 10) with older version
    const repo_url_high = try ctx.allocator.print("file://{s}/repo-high", .{test_env.path});
    defer ctx.allocator.free(repo_url_high);
    var repo_high_priority = try RepoCache.init(ctx, "repo-high-priority", repo_url_high, &.{}, 10);
    defer repo_high_priority.deinit();
    try initTestRepository(&repo_high_priority);

    // Create low-priority repo (priority 100) with newer version
    const repo_url_low = try ctx.allocator.print("file://{s}/repo-low", .{test_env.path});
    defer ctx.allocator.free(repo_url_low);
    var repo_low_priority = try RepoCache.init(ctx, "repo-low-priority", repo_url_low, &.{}, 100);
    defer repo_low_priority.deinit();
    try initTestRepository(&repo_low_priority);

    // Insert package "A" version 1.0.0 in high-priority repo
    if (repo_high_priority.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try ctx.allocator.dupe(u8, "A");
        pkg.version = try ctx.allocator.dupe(u8, "1.0.0");
        pkg.release = 1;
        pkg.arch = try ctx.allocator.dupe(u8, currentTargetArch());
        pkg.signature = try ctx.allocator.dupe(u8, "sig");
        pkg.content_hash = try ctx.allocator.dupe(u8, "hash1");
        pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("1", 64));
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    // Insert package "A" version 2.0.0 in low-priority repo
    if (repo_low_priority.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try ctx.allocator.dupe(u8, "A");
        pkg.version = try ctx.allocator.dupe(u8, "2.0.0");
        pkg.release = 1;
        pkg.arch = try ctx.allocator.dupe(u8, currentTargetArch());
        pkg.signature = try ctx.allocator.dupe(u8, "sig");
        pkg.content_hash = try ctx.allocator.dupe(u8, "hash2");
        pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("2", 64));
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    // Resolve package "A" - should pick version 2.0.0 from low-priority repo
    var repocaches = [_]*RepoCache{ &repo_high_priority, &repo_low_priority };
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], ctx.allocator);
    defer result.deinit();

    // Verify we got exactly one package
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);

    // Verify it's version 2.0.0 (higher version wins despite lower priority)
    const resolved_pkg = result.packages[0];
    try std.testing.expect(resolved_pkg.pkg.version != null);
    try std.testing.expectEqualStrings("2.0.0", resolved_pkg.pkg.version.?);
    try std.testing.expectEqualStrings("hash2", resolved_pkg.pkg.content_hash);
}

test "resolve prefers current exact selection over newer version" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-preferred", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-preferred", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "2.0.0", &.{});

    const requirements = [_]Requirement{
        .{ .name = "A", .constraint_expr = null },
    };
    const preferred = [_]PreferredSelection{
        .{
            .name = "A",
            .version = "1.0.0",
            .release = 1,
            .arch = currentTargetArch(),
            .content_hash = "hash-A-1.0.0",
        },
    };

    var repocaches = [_]*RepoCache{&repocache};
    var result = try withRequirements(ctx, &requirements, repocaches[0..], &preferred, allocator);
    defer result.deinit();

    // Preferred selection should NOT hold back upgrades — newer version wins
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("2.0.0", result.packages[0].pkg.version.?);
}

test "resolve selects the exact artifact a content-hash requirement names" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-locked", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-locked", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "2.0.0", &.{});
    var repocaches = [_]*RepoCache{&repocache};

    // An older artifact named by hash is selected over the newest version.
    const locked = [_]Requirement{.{ .name = "A", .content_hash = "hash-A-1.0.0" }};
    var result = try withRequirements(ctx, &locked, repocaches[0..], &.{}, allocator);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("1.0.0", result.packages[0].pkg.version.?);

    // A dependency on A listed before the locked requirement for A must not
    // settle A first and hand the newest version to the locked requirement.
    var dep_on_a = try package.Dependency.initWithConstraint(allocator, "A", try package.DependencyType.fromString("elf-needed"), ">=1.0");
    defer dep_on_a.deinit(allocator);
    try insertVersionedTestPackage(ctx, &repocache, "B", "1.0.0", &.{dep_on_a});
    const dependency_first = [_]Requirement{
        .{ .name = "B" },
        .{ .name = "A", .content_hash = "hash-A-1.0.0" },
    };
    var with_dependency = try withRequirements(ctx, &dependency_first, repocaches[0..], &.{}, allocator);
    defer with_dependency.deinit();
    try std.testing.expectEqual(@as(usize, 2), with_dependency.packages.len);
    for (with_dependency.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "A")) {
            try std.testing.expectEqualStrings("1.0.0", resolved.pkg.version.?);
        }
    }

    // In a fully locked file the dependent can come first: its dependency on
    // A must still take the locked A, not the newest.
    const all_locked = [_]Requirement{
        .{ .name = "B", .content_hash = "hash-B-1.0.0" },
        .{ .name = "A", .content_hash = "hash-A-1.0.0" },
    };
    var locked_result = try withRequirements(ctx, &all_locked, repocaches[0..], &.{}, allocator);
    defer locked_result.deinit();
    try std.testing.expectEqual(@as(usize, 2), locked_result.packages.len);
    for (locked_result.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "A")) {
            try std.testing.expectEqualStrings("1.0.0", resolved.pkg.version.?);
        }
    }

    // A hash no candidate has is unsatisfiable, not a reason to pick another.
    const missing = [_]Requirement{.{ .name = "A", .content_hash = "hash-A-9.9.9" }};
    try std.testing.expectError(
        ResolverError.UnsatisfiableDependencies,
        withRequirements(ctx, &missing, repocaches[0..], &.{}, allocator),
    );
}

/// Insert one artifact with an explicit content hash, optionally providing
/// `provision` and depending on `dependency` with `constraint`.
fn insertTestArtifact(
    ctx: *Context,
    repo: *RepoCache,
    name: []const u8,
    version: []const u8,
    content_hash: []const u8,
    provision: ?[]const u8,
    dependency: ?[]const u8,
    constraint: ?[]const u8,
) !void {
    var pkg = package.Package.init(ctx);
    defer pkg.deinit();
    pkg.name = try ctx.allocator.dupe(u8, name);
    pkg.version = try ctx.allocator.dupe(u8, version);
    pkg.release = 1;
    pkg.arch = try ctx.allocator.dupe(u8, currentTargetArch());
    pkg.signature = try ctx.allocator.dupe(u8, "sig");
    pkg.content_hash = try ctx.allocator.dupe(u8, content_hash);
    pkg.archive_hash = try ctx.allocator.dupe(u8, repeat("c", 64));
    if (provision) |p| try pkg.addProvision(p, .elf_soname);
    if (dependency) |d| try pkg.addDependencyWithConstraint(d, try package.DependencyType.fromString("elf-needed"), constraint);
    _ = try repo.repository.?.db.insertPackageTransaction(&pkg, null);
}

test "a lock holds for dependencies that name the locked package or a provision it supplies" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-lock-deps", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-lock-deps", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertTestArtifact(ctx, &repocache, "L", "1.0.0", "hash-L-1", "libl.so.1", null, null);
    try insertTestArtifact(ctx, &repocache, "L", "2.0.0", "hash-L-2", "libl.so.1", null, null);
    // N needs L itself at 2.0; P needs the soname L provides, at 2.0.
    try insertTestArtifact(ctx, &repocache, "N", "1.0.0", "hash-N-1", null, "L", ">=2.0.0");
    try insertTestArtifact(ctx, &repocache, "P", "1.0.0", "hash-P-1", null, "libl.so.1", ">=2.0.0");

    // With L locked to 1.0, neither dependency may add L 2.0 beside it. A
    // dependency naming L itself was already held by the lock on the
    // requirement's name; it stays here as a regression guard. Only the
    // provision case depends on checking each candidate's own name.
    const by_name = [_]Requirement{ .{ .name = "L", .content_hash = "hash-L-1" }, .{ .name = "N" } };
    try std.testing.expectError(
        ResolverError.UnsatisfiableDependencies,
        withRequirements(ctx, &by_name, repocaches[0..], &.{}, allocator),
    );
    const by_provision = [_]Requirement{ .{ .name = "L", .content_hash = "hash-L-1" }, .{ .name = "P" } };
    try std.testing.expectError(
        ResolverError.UnsatisfiableDependencies,
        withRequirements(ctx, &by_provision, repocaches[0..], &.{}, allocator),
    );

    // Unlocked, the same files resolve to L 2.0.
    const unlocked = [_]Requirement{ .{ .name = "L" }, .{ .name = "P" } };
    var result = try withRequirements(ctx, &unlocked, repocaches[0..], &.{}, allocator);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.packages.len);
    for (result.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "L")) try std.testing.expectEqualStrings("2.0.0", resolved.pkg.version.?);
    }
}

test "a lock chooses between equal artifacts from two repositories of the same priority" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const url_one = try allocator.print("file://{s}/repo-one", .{test_env.path});
    defer allocator.free(url_one);
    const url_two = try allocator.print("file://{s}/repo-two", .{test_env.path});
    defer allocator.free(url_two);
    var repo_one = try RepoCache.init(ctx, "repo-one", url_one, &.{}, 100);
    defer repo_one.deinit();
    var repo_two = try RepoCache.init(ctx, "repo-two", url_two, &.{}, 100);
    defer repo_two.deinit();
    try initTestRepository(&repo_one);
    try initTestRepository(&repo_two);
    try insertTestArtifact(ctx, &repo_one, "A", "1.0.0", "hash-A-one", null, null, null);
    try insertTestArtifact(ctx, &repo_two, "A", "1.0.0", "hash-A-two", null, null, null);
    var repocaches = [_]*RepoCache{ &repo_one, &repo_two };

    // Without a lock the choice is ambiguous.
    const loose = [_]Requirement{.{ .name = "A" }};
    try std.testing.expectError(
        ResolverError.ConflictingProvisions,
        withRequirements(ctx, &loose, repocaches[0..], &.{}, allocator),
    );

    // A lock names one of them.
    const locked = [_]Requirement{.{ .name = "A", .content_hash = "hash-A-two" }};
    var result = try withRequirements(ctx, &locked, repocaches[0..], &.{}, allocator);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("hash-A-two", result.packages[0].pkg.content_hash);
}

test "resolve prefers current selection when it is already the latest" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-preferred-latest", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-preferred-latest", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "A", "2.0.0", &.{});

    const requirements = [_]Requirement{
        .{ .name = "A", .constraint_expr = null },
    };
    const preferred = [_]PreferredSelection{
        .{
            .name = "A",
            .version = "2.0.0",
            .release = 1,
            .arch = currentTargetArch(),
            .content_hash = "hash-A-2.0.0",
        },
    };

    var repocaches = [_]*RepoCache{&repocache};
    var result = try withRequirements(ctx, &requirements, repocaches[0..], &preferred, allocator);
    defer result.deinit();

    // When preferred IS the latest, it should still be selected
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("2.0.0", result.packages[0].pkg.version.?);
}

// Provider selection across different package names must not compare versions.
// Two packages that both provide the same soname are not comparable by version
// (e.g. "libglvnd" 1.7.0 vs "mesa" 26.0.3): version comparison is meaningful
// only within a single package identity. The tiebreaker for cross-package
// provider selection is repo priority.
test "resolve picks higher-priority provider when soname is provided by different packages" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    // High-priority (priority 50) repo carries "dispatch" 1.7.0 which provides libEGL.so.1.
    const repo_url_high = try allocator.print("file://{s}/repo-dispatch", .{test_env.path});
    defer allocator.free(repo_url_high);
    var repo_high = try RepoCache.init(ctx, "repo-dispatch", repo_url_high, &.{}, 50);
    defer repo_high.deinit();
    try initTestRepository(&repo_high);

    if (repo_high.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try allocator.dupe(u8, "dispatch");
        pkg.version = try allocator.dupe(u8, "1.7.0");
        pkg.release = 1;
        pkg.arch = try allocator.dupe(u8, currentTargetArch());
        pkg.signature = try allocator.dupe(u8, "sig");
        pkg.content_hash = try allocator.dupe(u8, "hash-dispatch");
        pkg.archive_hash = try allocator.dupe(u8, repeat("d", 64));
        try pkg.addProvision("libEGL.so.1", .elf_soname);
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    // Low-priority (priority 100) repo carries "monolith" 26.0.3 which also
    // provides libEGL.so.1. The version number is much larger — the bug we're
    // testing for is picking this one purely because 26.0.3 > 1.7.0.
    const repo_url_low = try allocator.print("file://{s}/repo-monolith", .{test_env.path});
    defer allocator.free(repo_url_low);
    var repo_low = try RepoCache.init(ctx, "repo-monolith", repo_url_low, &.{}, 100);
    defer repo_low.deinit();
    try initTestRepository(&repo_low);

    if (repo_low.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try allocator.dupe(u8, "monolith");
        pkg.version = try allocator.dupe(u8, "26.0.3");
        pkg.release = 5;
        pkg.arch = try allocator.dupe(u8, currentTargetArch());
        pkg.signature = try allocator.dupe(u8, "sig");
        pkg.content_hash = try allocator.dupe(u8, "hash-monolith");
        pkg.archive_hash = try allocator.dupe(u8, repeat("m", 64));
        try pkg.addProvision("libEGL.so.1", .elf_soname);
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    var repocaches = [_]*RepoCache{ &repo_high, &repo_low };
    var result = try resolve(ctx, &.{"libEGL.so.1"}, repocaches[0..], allocator);
    defer result.deinit();

    // Repo priority should decide: dispatch (priority 50) wins over monolith
    // (priority 100), regardless of the version numbers.
    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("dispatch", result.packages[0].pkg.name.?);
}

// When two different packages provide the same soname at the same repo
// priority, the resolver must not silently pick one via arbitrary sort order.
// This is a genuine ambiguity that requires human resolution.
test "resolve flags ambiguity when different packages provide the same soname at same priority" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    ctx.resetDiagnostics();
    defer ctx.resetDiagnostics();

    const repo_url = try allocator.print("file://{s}/repo-shared-provision", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-shared-provision", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    if (repocache.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try allocator.dupe(u8, "provider-a");
        pkg.version = try allocator.dupe(u8, "1.0.0");
        pkg.release = 1;
        pkg.arch = try allocator.dupe(u8, currentTargetArch());
        pkg.signature = try allocator.dupe(u8, "sig");
        pkg.content_hash = try allocator.dupe(u8, "hash-a");
        pkg.archive_hash = try allocator.dupe(u8, repeat("a", 64));
        try pkg.addProvision("libshared.so.1", .elf_soname);
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    if (repocache.repository) |*repo| {
        var pkg = package.Package.init(ctx);
        defer pkg.deinit();
        pkg.name = try allocator.dupe(u8, "provider-b");
        pkg.version = try allocator.dupe(u8, "2.0.0");
        pkg.release = 1;
        pkg.arch = try allocator.dupe(u8, currentTargetArch());
        pkg.signature = try allocator.dupe(u8, "sig");
        pkg.content_hash = try allocator.dupe(u8, "hash-b");
        pkg.archive_hash = try allocator.dupe(u8, repeat("b", 64));
        try pkg.addProvision("libshared.so.1", .elf_soname);
        _ = try repo.db.insertPackageTransaction(&pkg, null);
    }

    var repocaches = [_]*RepoCache{&repocache};
    try std.testing.expectError(
        ResolverError.ConflictingProvisions,
        resolve(ctx, &.{"libshared.so.1"}, repocaches[0..], allocator),
    );

    const diag = ctx.getDiagnosticContext();
    const details = diag.details orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, details, "ambiguous providers") != null);
}

test "resolve upgrades current selection when new dependency requires it" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-required-upgrade", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-required-upgrade", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "2.0.0", &.{});

    var dep = try package.Dependency.initWithConstraint(allocator, "A", try package.DependencyType.fromString("elf-needed"), ">=2.0");
    defer dep.deinit(allocator);
    try insertVersionedTestPackage(ctx, &repocache, "X", "1.0.0", &.{dep});

    const requirements = [_]Requirement{
        .{ .name = "X", .constraint_expr = null },
        .{ .name = "A", .constraint_expr = null },
    };
    const preferred = [_]PreferredSelection{
        .{
            .name = "A",
            .version = "1.0.0",
            .release = 1,
            .arch = currentTargetArch(),
            .content_hash = "hash-A-1.0.0",
        },
    };

    var repocaches = [_]*RepoCache{&repocache};
    var result = try withRequirements(ctx, &requirements, repocaches[0..], &preferred, allocator);
    defer result.deinit();

    var a_version: ?[]const u8 = null;
    for (result.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "A")) {
            a_version = resolved.pkg.version.?;
            break;
        }
    }

    try std.testing.expect(a_version != null);
    try std.testing.expectEqualStrings("2.0.0", a_version.?);
}

test "resolve falls back to older version when latest fails constraint" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-constrained", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-constrained", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "dep", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "dep", "2.0.0", &.{});

    var dep = try package.Dependency.initWithConstraint(allocator, "dep", try package.DependencyType.fromString("elf-needed"), "<2.0");
    defer dep.deinit(allocator);
    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{dep});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 2), result.packages.len);

    var dep_version: ?[]const u8 = null;
    for (result.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "dep")) {
            dep_version = resolved.pkg.version.?;
            break;
        }
    }

    try std.testing.expect(dep_version != null);
    try std.testing.expectEqualStrings("1.0.0", dep_version.?);
}

test "resolve backtracks to lower-ranked dependency candidate after rollback" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-backtrack", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-backtrack", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    try insertVersionedTestPackage(ctx, &repocache, "dep", "1.0.0", &.{});

    var missing_dep = try package.Dependency.init(allocator, "missing", try package.DependencyType.fromString("elf-needed"));
    defer missing_dep.deinit(allocator);
    try insertVersionedTestPackage(ctx, &repocache, "dep", "2.0.0", &.{missing_dep});

    var dep_requirement = try package.Dependency.init(allocator, "dep", try package.DependencyType.fromString("elf-needed"));
    defer dep_requirement.deinit(allocator);
    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{dep_requirement});

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], allocator);
    defer result.deinit();

    var dep_version: ?[]const u8 = null;
    for (result.packages) |resolved| {
        if (std.mem.eql(u8, resolved.pkg.name.?, "dep")) {
            dep_version = resolved.pkg.version.?;
            break;
        }
    }

    try std.testing.expect(dep_version != null);
    try std.testing.expectEqualStrings("1.0.0", dep_version.?);
}

fn expectResolvedVersions(result: *const ResolutionResult, expected: []const [2][]const u8) !void {
    try std.testing.expectEqual(expected.len, result.packages.len);
    for (expected) |want| {
        for (result.packages) |resolved| {
            if (!std.mem.eql(u8, resolved.pkg.name.?, want[0])) continue;
            try std.testing.expectEqualStrings(want[1], resolved.pkg.version.?);
            break;
        } else return error.TestExpectedEqual;
    }
}

test "a transaction that cannot be absorbed keeps its whole record" {
    const allocator = std.testing.allocator;
    // One reservation for each of the three lists.
    for (0..3) |fail_index| {
        var nested = GraphTxn.init(allocator);
        defer nested.deinit();
        try nested.recordNode("liba");
        try nested.recordEdge("liba", "libb");
        try nested.reserveRequirementKey();
        nested.recordRequirementKey("libb");

        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        var parent = GraphTxn.init(failing.allocator());
        defer parent.deinit();

        try std.testing.expectError(ResolverError.OutOfMemory, parent.absorb(&nested));
        try std.testing.expectEqual(@as(usize, 0), parent.added_nodes.items.len);
        try std.testing.expectEqual(@as(usize, 0), parent.added_edges.items.len);
        try std.testing.expectEqual(@as(usize, 0), parent.added_requirement_keys.items.len);
        try std.testing.expectEqual(@as(usize, 1), nested.added_nodes.items.len);
        try std.testing.expectEqual(@as(usize, 1), nested.added_edges.items.len);
        try std.testing.expectEqual(@as(usize, 1), nested.added_requirement_keys.items.len);
    }
}

test "a requirement that cannot be recorded is not cached" {
    const allocator = std.testing.allocator;
    var resolved_requirements = std.StringHashMap([]const u8).init(allocator);
    defer deinitResolvedRequirements(&resolved_requirements, allocator);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var txn = GraphTxn.init(failing.allocator());
    defer txn.deinit();

    try std.testing.expectError(
        ResolverError.OutOfMemory,
        cacheResolvedRequirement(&resolved_requirements, allocator, "liba", "liba|1.0.0|1|any", &txn),
    );
    try std.testing.expectEqual(@as(usize, 0), resolved_requirements.count());
}

test "resolve drops the dependencies of a candidate it gives up on" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-leftover", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-leftover", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    const elf_needed = try package.DependencyType.fromString("elf-needed");
    var liba = try package.Dependency.init(allocator, "liba", elf_needed);
    defer liba.deinit(allocator);
    var libb = try package.Dependency.init(allocator, "libb", elf_needed);
    defer libb.deinit(allocator);
    var missing = try package.Dependency.init(allocator, "missing", elf_needed);
    defer missing.deinit(allocator);

    // app 2.0 brings in liba, and through it libb, before it fails.
    try insertVersionedTestPackage(ctx, &repocache, "libb", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "liba", "1.0.0", &.{libb});
    try insertVersionedTestPackage(ctx, &repocache, "app", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "app", "2.0.0", &.{ liba, missing });

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"app"}, repocaches[0..], allocator);
    defer result.deinit();

    try expectResolvedVersions(&result, &.{.{ "app", "1.0.0" }});
}

test "resolve forgets requirements met by a candidate it gives up on" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo-forget", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-forget", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    const elf_needed = try package.DependencyType.fromString("elf-needed");
    var app = try package.Dependency.init(allocator, "app", elf_needed);
    defer app.deinit(allocator);
    var liba = try package.Dependency.init(allocator, "liba", elf_needed);
    defer liba.deinit(allocator);
    var libc = try package.Dependency.init(allocator, "libc", elf_needed);
    defer libc.deinit(allocator);
    var missing = try package.Dependency.init(allocator, "missing", elf_needed);
    defer missing.deinit(allocator);

    // liba needs app, which app 2.0 meets until it fails. libc then asks for
    // app again, and must get app 1.0.
    try insertVersionedTestPackage(ctx, &repocache, "liba", "1.0.0", &.{app});
    try insertVersionedTestPackage(ctx, &repocache, "libc", "1.0.0", &.{app});
    try insertVersionedTestPackage(ctx, &repocache, "app", "1.0.0", &.{libc});
    try insertVersionedTestPackage(ctx, &repocache, "app", "2.0.0", &.{ liba, missing });

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"app"}, repocaches[0..], allocator);
    defer result.deinit();

    try expectResolvedVersions(&result, &.{ .{ "app", "1.0.0" }, .{ "libc", "1.0.0" } });
    for (result.packages) |resolved| {
        try std.testing.expectEqual(@as(usize, 1), resolved.dependency_names.len);
    }
}

// Spec #10: Path conflicts = hard error
// Per spec #10, path conflicts (two packages own same path) are hard errors
// detected during profile building. This test resolves two packages that both
// claim /usr/bin/foo, then verifies the PathConflictDetector catches the conflict.
test "resolved packages with same path produce path conflict error" {
    const th = @import("test_helpers.zig");
    const profile = @import("profile.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    // Insert two packages that both provide /usr/bin/foo
    if (repocache.repository) |*repo| {
        var pkg_a = package.Package.init(ctx);
        defer pkg_a.deinit();
        pkg_a.name = try allocator.dupe(u8, "pkg-a");
        pkg_a.version = try allocator.dupe(u8, "1.0.0");
        pkg_a.release = 1;
        pkg_a.arch = try allocator.dupe(u8, currentTargetArch());
        pkg_a.signature = try allocator.dupe(u8, "sig-a");
        pkg_a.content_hash = try allocator.dupe(u8, "aaaa");
        pkg_a.archive_hash = try allocator.dupe(u8, repeat("a", 64));
        _ = try repo.db.insertPackageTransaction(&pkg_a, null);
    }

    if (repocache.repository) |*repo| {
        var pkg_b = package.Package.init(ctx);
        defer pkg_b.deinit();
        pkg_b.name = try allocator.dupe(u8, "pkg-b");
        pkg_b.version = try allocator.dupe(u8, "1.0.0");
        pkg_b.release = 1;
        pkg_b.arch = try allocator.dupe(u8, currentTargetArch());
        pkg_b.signature = try allocator.dupe(u8, "sig-b");
        pkg_b.content_hash = try allocator.dupe(u8, "bbbb");
        pkg_b.archive_hash = try allocator.dupe(u8, repeat("b", 64));
        _ = try repo.db.insertPackageTransaction(&pkg_b, null);
    }

    // Resolve both packages - resolver succeeds (it doesn't check file paths)
    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{ "pkg-a", "pkg-b" }, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 2), result.packages.len);

    // Simulate profile building: both packages claim /usr/bin/foo with different targets
    // This is what profile.zig does when building a generation
    var detector = profile.PathConflictDetector.init(allocator);
    defer detector.deinit();

    // pkg-a claims /usr/bin/foo -> /mere/store/aaaa-pkg-a-1.0.0/usr/bin/foo
    _ = try detector.recordPath("usr/bin/foo", "/mere/store/aaaa-pkg-a-1.0.0", "pkg-a");
    // pkg-b claims /usr/bin/foo -> /mere/store/bbbb-pkg-b-1.0.0/usr/bin/foo (different target)
    _ = try detector.recordPath("usr/bin/foo", "/mere/store/bbbb-pkg-b-1.0.0", "pkg-b");

    // Path conflict must be detected as a hard error
    try std.testing.expect(detector.hasConflicts());
    try std.testing.expectEqual(@as(usize, 1), detector.conflictCount());

    const conflicts = detector.getConflicts();
    try std.testing.expectEqualStrings("usr/bin/foo", conflicts[0].path);
    try std.testing.expectEqualStrings("pkg-a", conflicts[0].package_a);
    try std.testing.expectEqualStrings("pkg-b", conflicts[0].package_b);
}

test "resolve filters out foreign-arch packages" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-arch-filter", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-arch-filter", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    if (repocache.repository) |*repo| {
        var foreign_pkg = package.Package.init(ctx);
        defer foreign_pkg.deinit();
        foreign_pkg.name = try allocator.dupe(u8, "A");
        foreign_pkg.version = try allocator.dupe(u8, "2.0.0");
        foreign_pkg.release = 1;
        foreign_pkg.arch = try allocator.dupe(u8, alternateTestArch());
        foreign_pkg.signature = try allocator.dupe(u8, "sig-foreign");
        foreign_pkg.content_hash = try allocator.dupe(u8, "foreign-hash");
        foreign_pkg.archive_hash = try allocator.dupe(u8, repeat("f", 64));
        _ = try repo.db.insertPackageTransaction(&foreign_pkg, null);
    }

    if (repocache.repository) |*repo| {
        var host_pkg = package.Package.init(ctx);
        defer host_pkg.deinit();
        host_pkg.name = try allocator.dupe(u8, "A");
        host_pkg.version = try allocator.dupe(u8, "1.0.0");
        host_pkg.release = 1;
        host_pkg.arch = try allocator.dupe(u8, currentTargetArch());
        host_pkg.signature = try allocator.dupe(u8, "sig-host");
        host_pkg.content_hash = try allocator.dupe(u8, "host-hash");
        host_pkg.archive_hash = try allocator.dupe(u8, repeat("h", 64));
        _ = try repo.db.insertPackageTransaction(&host_pkg, null);
    }

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings("1.0.0", result.packages[0].pkg.version.?);
    try std.testing.expectEqualStrings(currentTargetArch(), result.packages[0].pkg.arch.?);
}

test "resolve prefers exact host arch over any when tied" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-any-tie", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-any-tie", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    if (repocache.repository) |*repo| {
        var any_pkg = package.Package.init(ctx);
        defer any_pkg.deinit();
        any_pkg.name = try allocator.dupe(u8, "A");
        any_pkg.version = try allocator.dupe(u8, "1.0.0");
        any_pkg.release = 1;
        any_pkg.arch = try allocator.dupe(u8, "any");
        any_pkg.signature = try allocator.dupe(u8, "sig-any");
        any_pkg.content_hash = try allocator.dupe(u8, "any-hash");
        any_pkg.archive_hash = try allocator.dupe(u8, repeat("a", 64));
        _ = try repo.db.insertPackageTransaction(&any_pkg, null);
    }

    if (repocache.repository) |*repo| {
        var host_pkg = package.Package.init(ctx);
        defer host_pkg.deinit();
        host_pkg.name = try allocator.dupe(u8, "A");
        host_pkg.version = try allocator.dupe(u8, "1.0.0");
        host_pkg.release = 1;
        host_pkg.arch = try allocator.dupe(u8, currentTargetArch());
        host_pkg.signature = try allocator.dupe(u8, "sig-host");
        host_pkg.content_hash = try allocator.dupe(u8, "host-hash");
        host_pkg.archive_hash = try allocator.dupe(u8, repeat("b", 64));
        _ = try repo.db.insertPackageTransaction(&host_pkg, null);
    }

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{"A"}, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.packages.len);
    try std.testing.expectEqualStrings(currentTargetArch(), result.packages[0].pkg.arch.?);
}

test "resolve fails cleanly when dependency recursion depth exceeds limit" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-depth-limit", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-depth-limit", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    const chain_len = max_requirement_depth + 2;
    var i: usize = 0;
    while (i < chain_len) : (i += 1) {
        const name = try allocator.print("deep-{d}", .{i});
        try names.append(allocator, name);
    }

    i = 0;
    while (i < chain_len) : (i += 1) {
        if (i + 1 < chain_len) {
            const deps = [_][]const u8{names.items[i + 1]};
            try insertTestPackage(ctx, &repocache, names.items[i], deps[0..]);
        } else {
            try insertTestPackage(ctx, &repocache, names.items[i], &.{});
        }
    }

    var repocaches = [_]*RepoCache{&repocache};
    try std.testing.expectError(
        ResolverError.UnsatisfiableDependencies,
        resolve(ctx, &.{names.items[0]}, repocaches[0..], allocator),
    );
}

test "resolve handles larger dependency chain deterministically" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-large-chain", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-large-chain", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    const chain_len: usize = 128;
    var i: usize = 0;
    while (i < chain_len) : (i += 1) {
        const name = try allocator.print("chain-{d}", .{i});
        try names.append(allocator, name);
    }

    i = 0;
    while (i < chain_len) : (i += 1) {
        if (i + 1 < chain_len) {
            const deps = [_][]const u8{names.items[i + 1]};
            try insertTestPackage(ctx, &repocache, names.items[i], deps[0..]);
        } else {
            try insertTestPackage(ctx, &repocache, names.items[i], &.{});
        }
    }

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{names.items[0]}, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(chain_len, result.packages.len);

    const root_order = findInstallOrder(&result, names.items[0]) orelse unreachable;
    const leaf_order = findInstallOrder(&result, names.items[chain_len - 1]) orelse unreachable;
    try std.testing.expect(leaf_order < root_order);
}

test "resolve fails when pin directory is unreadable" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;

    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-pin-perm", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-pin-perm", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    try insertTestPackage(ctx, &repocache, "A", &.{});

    const gc_roots = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "gc-roots" });
    defer allocator.free(gc_roots);
    try @import("path.zig").ensureDirExists(gc_roots);

    const gc_roots_z = try allocator.dupeSentinel(u8, gc_roots, 0);
    defer allocator.free(gc_roots_z);
    switch (std.posix.errno(std.c.chmod(gc_roots_z, 0))) {
        .SUCCESS => {},
        else => return error.FileSystem,
    }
    defer _ = std.c.chmod(gc_roots_z, 0o755);

    var repocaches = [_]*RepoCache{&repocache};
    const result = resolve(ctx, &.{"A"}, repocaches[0..], allocator);
    if (result) |success| {
        var owned = success;
        defer owned.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(ResolverError.PermissionDenied, err);
    }
}

test "resolve handles larger SCC cycle" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;

    const repo_url = try allocator.print("file://{s}/repo-large-scc", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo-large-scc", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    const cycle_len: usize = 24;
    var i: usize = 0;
    while (i < cycle_len) : (i += 1) {
        const name = try allocator.print("scc-{d}", .{i});
        try names.append(allocator, name);
    }

    i = 0;
    while (i < cycle_len) : (i += 1) {
        const next = (i + 1) % cycle_len;
        const deps = [_][]const u8{names.items[next]};
        try insertTestPackage(ctx, &repocache, names.items[i], deps[0..]);
    }

    var repocaches = [_]*RepoCache{&repocache};
    var result = try resolve(ctx, &.{names.items[0]}, repocaches[0..], allocator);
    defer result.deinit();

    try std.testing.expectEqual(cycle_len, result.packages.len);
    try std.testing.expectEqual(@as(usize, 1), result.sccs.len);
    try std.testing.expectEqual(cycle_len, result.sccs[0].len);
}

test "resolve fails when a package cannot be read, instead of choosing another" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const repo_url = try ctx.allocator.print("file://{s}/repo", .{test_env.path});
    defer ctx.allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);

    // App 2.0 needs lib, which cannot be read; app 1.0 needs nothing.
    try insertVersionedTestPackage(ctx, &repocache, "app", "1.0", &.{});
    var dep = try package.Dependency.init(ctx.allocator, "lib", .elf_needed);
    defer dep.deinit(ctx.allocator);
    try insertVersionedTestPackage(ctx, &repocache, "app", "2.0", &.{dep});
    try insertVersionedTestPackage(ctx, &repocache, "lib", "1.0", &.{});
    const db = repocache.repository.?.db;
    var repocaches = [_]*RepoCache{&repocache};

    // An entry that can be read but not understood rules out only lib, and
    // so app 2.0.
    try db.exec("INSERT INTO dependencies (source_package_id, dependency_type, target_resource, target_type) VALUES (3, 'future-kind', 'x', 'x');");
    {
        var result = try resolve(ctx, &.{"app"}, repocaches[0..], ctx.allocator);
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), result.packages.len);
        try std.testing.expectEqualStrings("1.0", result.packages[0].pkg.version.?);
    }
    ctx.resetDiagnostics();

    try th.breakRow(db, "packages", "3");
    for ([_][]const u8{ "lib", "app" }) |name| {
        try std.testing.expectError(error.CorruptData, resolve(ctx, &.{name}, repocaches[0..], ctx.allocator));
        try errors.expectExplained(ctx, error.CorruptData, .{ .details = th.broken_row_reason, .frame = "looking up lib in repository 'repo'" });
        ctx.resetDiagnostics();
    }
}

test "resolve finds a package pinned to a version with an epoch" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "1:2.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "1:3.0.0", &.{});

    const requirements = [_]Requirement{.{ .name = "A", .constraint_expr = "==1:2.0.0" }};
    var result = try withRequirements(ctx, &requirements, repocaches[0..], &.{}, allocator);
    defer result.deinit();
    try std.testing.expectEqualStrings("1:2.0.0", result.packages[0].pkg.version.?);
}

test "resolve names a malformed version instead of blaming the constraint" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "abc:1.0", &.{});

    const requirements = [_]Requirement{.{ .name = "A", .constraint_expr = ">=1" }};
    const failure = withRequirements(ctx, &requirements, repocaches[0..], &.{}, allocator);
    try std.testing.expectError(ResolverError.InvalidInput, failure);
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "A", .details = "malformed version: abc:1.0" });
}

test "resolve explains a malformed constraint on a package already chosen" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});

    const requirements = [_]Requirement{ .{ .name = "A" }, .{ .name = "A", .constraint_expr = ">=abc:1" } };
    const failure = withRequirements(ctx, &requirements, repocaches[0..], &.{}, allocator);
    try std.testing.expectError(ResolverError.InvalidInput, failure);
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "A", .details = "not a valid version constraint: >=abc:1" });
}

test "resolve does not choose between versions it cannot compare" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "abc:1.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "2.0.0", &.{});

    // With and without a selection to upgrade from.
    const current = [_]PreferredSelection{.{
        .name = "A",
        .version = "1.0.0",
        .release = 1,
        .arch = currentTargetArch(),
        .content_hash = "hash-A-1.0.0",
    }};
    const requirements = [_]Requirement{.{ .name = "A" }};
    for ([_][]const PreferredSelection{ &.{}, &current }) |preferred| {
        const failure = withRequirements(ctx, &requirements, repocaches[0..], preferred, allocator);
        try std.testing.expectError(ResolverError.InvalidInput, failure);
        try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "A", .details = "malformed version: abc:1.0" });
        ctx.resetDiagnostics();
    }

    // An exact lock does not depend on the versions it excludes.
    const locked = [_]Requirement{.{ .name = "A", .content_hash = "hash-A-2.0.0" }};
    for ([_][]const PreferredSelection{ &.{}, &current }) |preferred| {
        var result = try withRequirements(ctx, &locked, repocaches[0..], preferred, allocator);
        defer result.deinit();
        try std.testing.expectEqualStrings("2.0.0", result.packages[0].pkg.version.?);
    }
}

test "resolve does not fall back to an older package over a malformed entry" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "abc:1.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "B", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "app", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "app", "2.0.0", &.{.{ .resource = "A", .dep_type = .elf_needed }});
    try insertVersionedTestPackage(ctx, &repocache, "tool", "1.0.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "tool", "2.0.0", &.{.{ .resource = "B", .dep_type = .elf_needed, .version_constraint = ">=abc:1" }});

    try std.testing.expectError(ResolverError.InvalidInput, resolve(ctx, &.{"app"}, repocaches[0..], allocator));
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "A", .details = "malformed version: abc:1.0", .frame = "app-2.0.0" });
    ctx.resetDiagnostics();
    try std.testing.expectError(ResolverError.InvalidInput, resolve(ctx, &.{"tool"}, repocaches[0..], allocator));
    try errors.expectExplained(ctx, error.InvalidInput, .{ .subject = "B", .details = "not a valid version constraint: >=abc:1", .frame = "tool-2.0.0" });
}

test "a pinned package does not depend on versions the pin excludes" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const ctx = &test_env.ctx;
    const allocator = ctx.allocator;
    const repo_url = try allocator.print("file://{s}/repo", .{test_env.path});
    defer allocator.free(repo_url);
    var repocache = try RepoCache.init(ctx, "repo", repo_url, &.{}, 100);
    defer repocache.deinit();
    try initTestRepository(&repocache);
    var repocaches = [_]*RepoCache{&repocache};

    try insertVersionedTestPackage(ctx, &repocache, "A", "abc:1.0", &.{});
    try insertVersionedTestPackage(ctx, &repocache, "A", "1.0.0", &.{});

    const store_path = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "store", repeat("a", 64) ++ "-A-1.0.0" });
    defer allocator.free(store_path);
    try @import("path.zig").ensureDirExists(store_path);
    const gc_roots = try std.fs.path.join(allocator, &.{ ctx.root_path, "mere", "gc-roots" });
    defer allocator.free(gc_roots);
    try pin.create(ctx, gc_roots, "keep-a", store_path, null);

    for ([_]?[]const u8{ null, ">=1" }) |constraint| {
        const requirements = [_]Requirement{.{ .name = "A", .constraint_expr = constraint }};
        var result = try withRequirements(ctx, &requirements, repocaches[0..], &.{}, allocator);
        defer result.deinit();
        try std.testing.expectEqualStrings("1.0.0", result.packages[0].pkg.version.?);
    }
}
