const std = @import("std");
const kdl = @import("kdl.zig");
const manifest = @import("manifest.zig");
const errors = @import("errors.zig");
const path = @import("path.zig");
const Context = @import("mere.zig").Context;

const Std = errors.StandardErrors;
pub const MetaError = Std.OutOfMemory || Std.FileSystem || Std.PermissionDenied || Std.InvalidInput || error{ParseError};

const max_file_size = 1024 * 1024;

pub const DependencyType = enum {
    elf_needed,
    elf_interpreter,
    script_interpreter,
    split_runtime,

    pub fn toNodeName(self: DependencyType) []const u8 {
        return switch (self) {
            .elf_needed => "elf-needed",
            .elf_interpreter => "elf-interpreter",
            .script_interpreter => "script-interpreter",
            .split_runtime => "split-runtime",
        };
    }

    pub fn fromNodeName(name: []const u8) ?DependencyType {
        if (std.mem.eql(u8, name, "elf-needed")) return .elf_needed;
        if (std.mem.eql(u8, name, "elf-interpreter")) return .elf_interpreter;
        if (std.mem.eql(u8, name, "script-interpreter")) return .script_interpreter;
        if (std.mem.eql(u8, name, "split-runtime")) return .split_runtime;
        return null;
    }
};

pub const ProvisionType = enum {
    elf_soname,
    bin,

    pub fn toNodeName(self: ProvisionType) []const u8 {
        return switch (self) {
            .elf_soname => "elf-soname",
            .bin => "bin",
        };
    }

    pub fn fromNodeName(name: []const u8) ?ProvisionType {
        if (std.mem.eql(u8, name, "elf-soname")) return .elf_soname;
        if (std.mem.eql(u8, name, "bin")) return .bin;
        return null;
    }
};

pub const Dependency = struct {
    dep_type: DependencyType,
    value: []const u8,
    version_constraint: ?[]const u8 = null,

    pub fn deinit(self: *Dependency, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
        if (self.version_constraint) |expr| allocator.free(expr);
    }
};

pub const Provision = struct {
    prov_type: ProvisionType,
    value: []const u8,

    pub fn deinit(self: *Provision, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
    }
};

pub const ServiceType = enum {
    daemon,
    oneshot,

    pub fn label(self: ServiceType) []const u8 {
        return switch (self) {
            .daemon => "daemon",
            .oneshot => "oneshot",
        };
    }

    pub fn fromString(value: []const u8) ?ServiceType {
        if (std.mem.eql(u8, value, "daemon")) return .daemon;
        if (std.mem.eql(u8, value, "oneshot")) return .oneshot;
        return null;
    }
};

/// Where a service's output goes.
pub const LogTarget = enum {
    /// Appended to the service's own file under /var/log.
    file,
    /// Kept in memory by the service manager.
    buffer,
    /// Shown on the system console.
    console,
    /// Discarded.
    none,

    pub fn fromString(value: []const u8) ?LogTarget {
        return std.meta.stringToEnum(LogTarget, value);
    }

    /// The target in a `log` node: a name, or the older true (file) and
    /// false (none). Null if the value is neither.
    pub fn fromValue(value: *const kdl.Value) ?LogTarget {
        if (value.getBoolean()) |enabled| return if (enabled) .file else .none;
        return fromString(value.getString() orelse return null);
    }
};

/// How a daemon says that it is ready: a line written to a file descriptor.
pub const Readiness = union(enum) {
    /// The daemon always writes to this descriptor.
    fd: i64,
    /// The service manager picks the descriptor and puts its number in this
    /// environment variable.
    variable: []const u8,

    /// The mechanism in a `ready-notification` node. Null if the value is
    /// neither a number nor a variable name. The name is borrowed from `value`.
    pub fn fromValue(value: *const kdl.Value) ?Readiness {
        if (value.getInteger()) |fd| return .{ .fd = fd };
        const name = value.getString() orelse return null;
        if (name.len == 0 or std.ascii.isDigit(name[0])) return null;
        for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return null;
        return .{ .variable = name };
    }

    pub fn dupe(self: Readiness, allocator: std.mem.Allocator) error{OutOfMemory}!Readiness {
        return switch (self) {
            .fd => self,
            .variable => |name| .{ .variable = try allocator.dupe(u8, name) },
        };
    }

    pub fn deinit(self: Readiness, allocator: std.mem.Allocator) void {
        switch (self) {
            .fd => {},
            .variable => |name| allocator.free(name),
        }
    }
};

pub const Service = struct {
    name: []const u8,
    service_type: ServiceType,
    command: std.ArrayList([]const u8),
    up: std.ArrayList([]const u8),
    down: std.ArrayList([]const u8),
    /// Services that must be running for this one to run.
    depends_on: std.ArrayList([]const u8),
    /// Services to start first, if they are there, whether or not they succeed.
    waits_for: std.ArrayList([]const u8),
    ready_notification: ?Readiness = null,
    essential: bool = false,
    log: LogTarget = .file,

    pub fn init(allocator: std.mem.Allocator) Service {
        _ = allocator;
        return .{
            .name = "",
            .service_type = .daemon,
            .command = .empty,
            .up = .empty,
            .down = .empty,
            .depends_on = .empty,
            .waits_for = .empty,
        };
    }

    pub fn deinit(self: *Service, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        for (self.command.items) |value| allocator.free(value);
        self.command.deinit(allocator);
        for (self.up.items) |value| allocator.free(value);
        self.up.deinit(allocator);
        for (self.down.items) |value| allocator.free(value);
        self.down.deinit(allocator);
        for (self.depends_on.items) |value| allocator.free(value);
        self.depends_on.deinit(allocator);
        for (self.waits_for.items) |value| allocator.free(value);
        self.waits_for.deinit(allocator);
        if (self.ready_notification) |readiness| readiness.deinit(allocator);
    }
};

pub const Realizer = struct {
    name: []const u8,
    inputs: std.ArrayList([]const u8) = .empty,
    command: std.ArrayList([]const u8) = .empty,

    pub fn init() Realizer {
        return .{ .name = "" };
    }

    pub fn deinit(self: *Realizer, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        for (self.inputs.items) |value| allocator.free(value);
        self.inputs.deinit(allocator);
        for (self.command.items) |value| allocator.free(value);
        self.command.deinit(allocator);
    }
};

pub const Data = struct {
    dependencies: std.ArrayList(Dependency),
    provisions: std.ArrayList(Provision),
    allocator: std.mem.Allocator,

    // Recipe metadata (optional, carried through for display/tracking)
    description: ?[]const u8 = null,
    url: ?[]const u8 = null,
    licenses: std.ArrayList([]const u8) = .empty,
    source_urls: std.ArrayList([]const u8) = .empty,
    services: std.ArrayList(Service) = .empty,
    realizers: std.ArrayList(Realizer) = .empty,

    pub fn init(allocator: std.mem.Allocator) Data {
        return Data{
            .dependencies = .empty,
            .provisions = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Data) void {
        for (self.dependencies.items) |*dep| {
            dep.deinit(self.allocator);
        }
        self.dependencies.deinit(self.allocator);

        for (self.provisions.items) |*prov| {
            prov.deinit(self.allocator);
        }
        self.provisions.deinit(self.allocator);

        if (self.description) |d| self.allocator.free(d);
        if (self.url) |u| self.allocator.free(u);
        for (self.licenses.items) |l| self.allocator.free(l);
        self.licenses.deinit(self.allocator);
        for (self.source_urls.items) |s| self.allocator.free(s);
        self.source_urls.deinit(self.allocator);
        for (self.services.items) |*service| service.deinit(self.allocator);
        self.services.deinit(self.allocator);
        for (self.realizers.items) |*realizer| realizer.deinit(self.allocator);
        self.realizers.deinit(self.allocator);
    }

    pub fn addDependency(self: *Data, dep_type: DependencyType, value: []const u8) MetaError!void {
        return self.addDependencyWithConstraint(dep_type, value, null);
    }

    pub fn addDependencyWithConstraint(
        self: *Data,
        dep_type: DependencyType,
        value: []const u8,
        version_constraint: ?[]const u8,
    ) MetaError!void {
        const value_copy = self.allocator.dupe(u8, value) catch return MetaError.OutOfMemory;
        errdefer self.allocator.free(value_copy);
        const version_copy = if (version_constraint) |expr|
            self.allocator.dupe(u8, expr) catch return MetaError.OutOfMemory
        else
            null;
        errdefer if (version_copy) |expr| self.allocator.free(expr);

        self.dependencies.append(self.allocator, Dependency{
            .dep_type = dep_type,
            .value = value_copy,
            .version_constraint = version_copy,
        }) catch return MetaError.OutOfMemory;
    }

    pub fn addProvision(self: *Data, prov_type: ProvisionType, value: []const u8) MetaError!void {
        const value_copy = self.allocator.dupe(u8, value) catch return MetaError.OutOfMemory;
        errdefer self.allocator.free(value_copy);

        self.provisions.append(self.allocator, Provision{
            .prov_type = prov_type,
            .value = value_copy,
        }) catch return MetaError.OutOfMemory;
    }

    pub fn populateFromPackage(self: *Data, pkg: anytype) MetaError!void {
        for (pkg.dependencies.items) |dep| {
            const dep_type: DependencyType = switch (dep.dep_type) {
                .elf_needed => .elf_needed,
                .elf_interpreter => .elf_interpreter,
                .script_interpreter => .script_interpreter,
                .split_runtime => .split_runtime,
            };
            try self.addDependencyWithConstraint(dep_type, dep.resource, dep.version_constraint);
        }

        for (pkg.provisions.items) |prov| {
            const prov_type: ProvisionType = switch (prov.prov_type) {
                .elf_soname => .elf_soname,
                .bin => .bin,
            };
            try self.addProvision(prov_type, prov.resource);
        }
    }

    pub fn addService(self: *Data, source: anytype) MetaError!void {
        var service = Service.init(self.allocator);
        errdefer service.deinit(self.allocator);

        service.name = self.allocator.dupe(u8, source.name) catch return MetaError.OutOfMemory;
        service.service_type = switch (source.service_type) {
            .daemon => .daemon,
            .oneshot => .oneshot,
        };
        if (source.ready_notification) |readiness|
            service.ready_notification = readiness.dupe(self.allocator) catch return MetaError.OutOfMemory;
        service.essential = source.essential;
        service.log = source.log;

        for (source.command.items) |value| {
            try appendDuped(self.allocator, &service.command, value);
        }
        for (source.up.items) |value| {
            try appendDuped(self.allocator, &service.up, value);
        }
        for (source.down.items) |value| {
            try appendDuped(self.allocator, &service.down, value);
        }
        for (source.depends_on.items) |value| {
            try appendDuped(self.allocator, &service.depends_on, value);
        }
        for (source.waits_for.items) |value| {
            try appendDuped(self.allocator, &service.waits_for, value);
        }

        try self.services.append(self.allocator, service);
    }

    pub fn addRealizer(self: *Data, source: anytype) MetaError!void {
        var realizer = Realizer.init();
        errdefer realizer.deinit(self.allocator);
        realizer.name = self.allocator.dupe(u8, source.name) catch return MetaError.OutOfMemory;
        for (source.inputs.items) |value| {
            try appendDuped(self.allocator, &realizer.inputs, value);
        }
        for (source.command.items) |value| {
            try appendDuped(self.allocator, &realizer.command, value);
        }
        try self.realizers.append(self.allocator, realizer);
    }

    /// Populate recipe-level metadata (description, homepage, licenses, source URLs).
    /// This data is carried through to repo.db for display and upstream tracking.
    pub fn populateRecipeMetadata(
        self: *Data,
        description: []const u8,
        url: ?[]const u8,
        licenses: []const []const u8,
        source_urls: []const []const u8,
    ) MetaError!void {
        if (description.len > 0) {
            const owned = self.allocator.dupe(u8, description) catch return MetaError.OutOfMemory;
            if (self.description) |previous| self.allocator.free(previous);
            self.description = owned;
        }
        if (url) |u| {
            const owned = self.allocator.dupe(u8, u) catch return MetaError.OutOfMemory;
            if (self.url) |previous| self.allocator.free(previous);
            self.url = owned;
        }
        for (licenses) |l| try appendDuped(self.allocator, &self.licenses, l);
        for (source_urls) |s| try appendDuped(self.allocator, &self.source_urls, s);
    }

    pub fn encode(self: *const Data, allocator: std.mem.Allocator) MetaError![]u8 {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(allocator);

        if (self.dependencies.items.len > 0) {
            buffer.appendSlice(allocator, "dependencies {\n") catch return MetaError.OutOfMemory;

            for (self.dependencies.items) |dep| {
                buffer.appendSlice(allocator, "    ") catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, dep.dep_type.toNodeName()) catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, " \"") catch return MetaError.OutOfMemory;
                for (dep.value) |c| {
                    if (c == '"') {
                        buffer.appendSlice(allocator, "\\\"") catch return MetaError.OutOfMemory;
                    } else if (c == '\\') {
                        buffer.appendSlice(allocator, "\\\\") catch return MetaError.OutOfMemory;
                    } else {
                        buffer.append(allocator, c) catch return MetaError.OutOfMemory;
                    }
                }
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
                if (dep.version_constraint) |expr| {
                    _ = buffer.pop();
                    buffer.appendSlice(allocator, " version=\"") catch return MetaError.OutOfMemory;
                    for (expr) |c| {
                        if (c == '"') {
                            buffer.appendSlice(allocator, "\\\"") catch return MetaError.OutOfMemory;
                        } else if (c == '\\') {
                            buffer.appendSlice(allocator, "\\\\") catch return MetaError.OutOfMemory;
                        } else {
                            buffer.append(allocator, c) catch return MetaError.OutOfMemory;
                        }
                    }
                    buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
                }
            }

            buffer.appendSlice(allocator, "}\n") catch return MetaError.OutOfMemory;
        }

        if (self.provisions.items.len > 0) {
            if (self.dependencies.items.len > 0) {
                buffer.append(allocator, '\n') catch return MetaError.OutOfMemory;
            }

            buffer.appendSlice(allocator, "provisions {\n") catch return MetaError.OutOfMemory;

            for (self.provisions.items) |prov| {
                buffer.appendSlice(allocator, "    ") catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, prov.prov_type.toNodeName()) catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, " \"") catch return MetaError.OutOfMemory;
                for (prov.value) |c| {
                    if (c == '"') {
                        buffer.appendSlice(allocator, "\\\"") catch return MetaError.OutOfMemory;
                    } else if (c == '\\') {
                        buffer.appendSlice(allocator, "\\\\") catch return MetaError.OutOfMemory;
                    } else {
                        buffer.append(allocator, c) catch return MetaError.OutOfMemory;
                    }
                }
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
            }

            buffer.appendSlice(allocator, "}\n") catch return MetaError.OutOfMemory;
        }

        // Encode recipe metadata if any fields are populated.
        const has_metadata = self.description != null or self.url != null or
            self.licenses.items.len > 0 or self.source_urls.items.len > 0;
        if (has_metadata) {
            if (self.dependencies.items.len > 0 or self.provisions.items.len > 0) {
                buffer.append(allocator, '\n') catch return MetaError.OutOfMemory;
            }

            buffer.appendSlice(allocator, "metadata {\n") catch return MetaError.OutOfMemory;

            if (self.description) |desc| {
                buffer.appendSlice(allocator, "    description \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, desc);
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
            }

            if (self.url) |u| {
                buffer.appendSlice(allocator, "    url \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, u);
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
            }

            for (self.licenses.items) |l| {
                buffer.appendSlice(allocator, "    license \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, l);
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
            }

            for (self.source_urls.items) |s| {
                buffer.appendSlice(allocator, "    source \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, s);
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
            }

            buffer.appendSlice(allocator, "}\n") catch return MetaError.OutOfMemory;
        }

        if (self.services.items.len > 0) {
            if (self.dependencies.items.len > 0 or self.provisions.items.len > 0 or self.description != null or
                self.url != null or self.licenses.items.len > 0 or self.source_urls.items.len > 0)
            {
                buffer.append(allocator, '\n') catch return MetaError.OutOfMemory;
            }

            buffer.appendSlice(allocator, "services {\n") catch return MetaError.OutOfMemory;
            for (self.services.items) |service| {
                buffer.appendSlice(allocator, "    service \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, service.name);
                buffer.appendSlice(allocator, "\" {\n        type \"") catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, service.service_type.label()) catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, "\"\n") catch return MetaError.OutOfMemory;
                try appendMetaArgs(&buffer, allocator, "command", service.command.items, 8);
                try appendMetaArgs(&buffer, allocator, "up", service.up.items, 8);
                try appendMetaArgs(&buffer, allocator, "down", service.down.items, 8);
                try appendMetaArgs(&buffer, allocator, "depends-on", service.depends_on.items, 8);
                try appendMetaArgs(&buffer, allocator, "waits-for", service.waits_for.items, 8);
                if (service.ready_notification) |readiness| {
                    const line = switch (readiness) {
                        .fd => |fd| allocator.print("        ready-notification {d}\n", .{fd}),
                        .variable => |name| allocator.print("        ready-notification \"{s}\"\n", .{name}),
                    } catch return MetaError.OutOfMemory;
                    defer allocator.free(line);
                    buffer.appendSlice(allocator, line) catch return MetaError.OutOfMemory;
                }
                if (service.essential) buffer.appendSlice(allocator, "        essential true\n") catch return MetaError.OutOfMemory;
                // true and false are what older releases read. A oneshot says
                // that it logs to a file, because one that says nothing does not.
                buffer.appendSlice(allocator, switch (service.log) {
                    .file => if (service.service_type == .oneshot) "        log true\n" else "",
                    .buffer => "        log \"buffer\"\n",
                    .console => "        log \"console\"\n",
                    .none => "        log false\n",
                }) catch return MetaError.OutOfMemory;
                buffer.appendSlice(allocator, "    }\n") catch return MetaError.OutOfMemory;
            }
            buffer.appendSlice(allocator, "}\n") catch return MetaError.OutOfMemory;
        }

        if (self.realizers.items.len > 0) {
            if (buffer.items.len > 0) buffer.append(allocator, '\n') catch return MetaError.OutOfMemory;
            buffer.appendSlice(allocator, "realizers {\n") catch return MetaError.OutOfMemory;
            for (self.realizers.items) |realizer| {
                buffer.appendSlice(allocator, "    realizer \"") catch return MetaError.OutOfMemory;
                try appendEscaped(&buffer, allocator, realizer.name);
                buffer.appendSlice(allocator, "\" {\n") catch return MetaError.OutOfMemory;
                try appendMetaArgs(&buffer, allocator, "inputs", realizer.inputs.items, 8);
                try appendMetaArgs(&buffer, allocator, "command", realizer.command.items, 8);
                buffer.appendSlice(allocator, "    }\n") catch return MetaError.OutOfMemory;
            }
            buffer.appendSlice(allocator, "}\n") catch return MetaError.OutOfMemory;
        }

        return buffer.toOwnedSlice(allocator) catch return MetaError.OutOfMemory;
    }

    pub fn parse(allocator: std.mem.Allocator, input: []const u8) MetaError!Data {
        var problem: ?[]const u8 = null;
        return parseDetailed(allocator, input, &problem);
    }

    /// `parse` that sets `problem` to what is wrong with `input` when it is
    /// refused. The text is static.
    fn parseDetailed(allocator: std.mem.Allocator, input: []const u8, problem: *?[]const u8) MetaError!Data {
        var meta = Data.init(allocator);
        errdefer meta.deinit();

        if (input.len == 0) {
            return meta;
        }

        var nodes = kdl.parseDocumentDetailed(allocator, input, problem) catch |err| {
            return switch (err) {
                kdl.KdlError.OutOfMemory => MetaError.OutOfMemory,
                kdl.KdlError.ParseError => MetaError.ParseError,
                else => MetaError.InvalidInput,
            };
        };
        defer {
            for (nodes.items) |*n| n.deinit();
            nodes.deinit(allocator);
        }

        for (nodes.items) |*node| {
            if (std.mem.eql(u8, node.name, "dependencies")) {
                for (node.children.items) |*child| {
                    if (DependencyType.fromNodeName(child.name)) |dep_type| {
                        if (child.getFirstArgString()) |value| {
                            const version_constraint = child.getStringProperty("version");
                            try meta.addDependencyWithConstraint(dep_type, value, version_constraint);
                        }
                    }
                }
            } else if (std.mem.eql(u8, node.name, "provisions")) {
                for (node.children.items) |*child| {
                    if (ProvisionType.fromNodeName(child.name)) |prov_type| {
                        if (child.getFirstArgString()) |value| {
                            try meta.addProvision(prov_type, value);
                        }
                    }
                }
            } else if (std.mem.eql(u8, node.name, "services")) {
                for (node.children.items) |*child| {
                    if (!std.mem.eql(u8, child.name, "service")) continue;
                    var service = Service.init(allocator);
                    errdefer service.deinit(allocator);
                    service.name = allocator.dupe(u8, child.getFirstArgString() orelse return invalid(problem, "a service has no name")) catch return MetaError.OutOfMemory;
                    const type_name = child.getChildString("type") orelse return invalid(problem, "a service has no known type");
                    service.service_type = ServiceType.fromString(type_name) orelse return invalid(problem, "a service has no known type");
                    if (child.findChild("ready-notification")) |ready| {
                        if (ready.arguments.items.len != 1) return invalid(problem, "a service has no known ready-notification");
                        const readiness = Readiness.fromValue(&ready.arguments.items[0]) orelse return invalid(problem, "a service has no known ready-notification");
                        service.ready_notification = readiness.dupe(allocator) catch return MetaError.OutOfMemory;
                    }
                    service.essential = child.getChildBool("essential") orelse false;
                    // Older releases recorded nothing for a oneshot that did not
                    // turn logging off, but never logged its output. It must not
                    // start to need a log file without being rebuilt.
                    if (service.service_type == .oneshot) service.log = .none;
                    if (child.findChild("log")) |log| {
                        if (log.arguments.items.len != 1) return invalid(problem, "a service has no known log target");
                        service.log = LogTarget.fromValue(&log.arguments.items[0]) orelse return invalid(problem, "a service has no known log target");
                    }
                    try parseServiceArgs(allocator, child, "command", &service.command, problem);
                    try parseServiceArgs(allocator, child, "up", &service.up, problem);
                    try parseServiceArgs(allocator, child, "down", &service.down, problem);
                    try parseServiceArgs(allocator, child, "depends-on", &service.depends_on, problem);
                    try parseServiceArgs(allocator, child, "waits-for", &service.waits_for, problem);
                    try meta.services.append(allocator, service);
                }
            } else if (std.mem.eql(u8, node.name, "realizers")) {
                for (node.children.items) |*child| {
                    if (!std.mem.eql(u8, child.name, "realizer")) continue;
                    var realizer = Realizer.init();
                    errdefer realizer.deinit(allocator);
                    realizer.name = allocator.dupe(u8, child.getFirstArgString() orelse return invalid(problem, "a realizer has no name")) catch return MetaError.OutOfMemory;
                    try parseServiceArgs(allocator, child, "inputs", &realizer.inputs, problem);
                    try parseServiceArgs(allocator, child, "command", &realizer.command, problem);
                    if (realizer.inputs.items.len == 0 or realizer.command.items.len == 0) return invalid(problem, "a realizer needs inputs and a command");
                    try meta.realizers.append(allocator, realizer);
                }
            } else if (std.mem.eql(u8, node.name, "metadata")) {
                for (node.children.items) |*child| {
                    if (std.mem.eql(u8, child.name, "description")) {
                        if (child.getFirstArgString()) |value| {
                            const owned = allocator.dupe(u8, value) catch return MetaError.OutOfMemory;
                            if (meta.description) |previous| allocator.free(previous);
                            meta.description = owned;
                        }
                    } else if (std.mem.eql(u8, child.name, "url")) {
                        if (child.getFirstArgString()) |value| {
                            const owned = allocator.dupe(u8, value) catch return MetaError.OutOfMemory;
                            if (meta.url) |previous| allocator.free(previous);
                            meta.url = owned;
                        }
                    } else if (std.mem.eql(u8, child.name, "license")) {
                        if (child.getFirstArgString()) |value| {
                            try appendDuped(allocator, &meta.licenses, value);
                        }
                    } else if (std.mem.eql(u8, child.name, "source")) {
                        if (child.getFirstArgString()) |value| {
                            try appendDuped(allocator, &meta.source_urls, value);
                        }
                    }
                }
            }
        }

        return meta;
    }
};

fn appendMetaArgs(
    buffer: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    name: []const u8,
    values: []const []const u8,
    indent: usize,
) MetaError!void {
    if (values.len == 0) return;
    try appendIndent(buffer, allocator, indent);
    buffer.appendSlice(allocator, name) catch return MetaError.OutOfMemory;
    for (values) |value| {
        buffer.append(allocator, ' ') catch return MetaError.OutOfMemory;
        buffer.append(allocator, '"') catch return MetaError.OutOfMemory;
        try appendEscaped(buffer, allocator, value);
        buffer.append(allocator, '"') catch return MetaError.OutOfMemory;
    }
    buffer.append(allocator, '\n') catch return MetaError.OutOfMemory;
}

/// Duplicate `value` and append it to `list`, freeing the copy if the append
/// fails so a failure never leaves an unowned allocation behind.
fn appendDuped(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) MetaError!void {
    const owned = allocator.dupe(u8, value) catch return MetaError.OutOfMemory;
    errdefer allocator.free(owned);
    list.append(allocator, owned) catch return MetaError.OutOfMemory;
}

fn appendIndent(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, count: usize) MetaError!void {
    var i: usize = 0;
    while (i < count) : (i += 1) buffer.append(allocator, ' ') catch return MetaError.OutOfMemory;
}

/// Refuse the metadata being parsed because of `why`.
fn invalid(problem: *?[]const u8, why: []const u8) MetaError {
    problem.* = why;
    return MetaError.InvalidInput;
}

fn parseServiceArgs(
    allocator: std.mem.Allocator,
    node: *const kdl.Node,
    comptime name: []const u8,
    values: *std.ArrayList([]const u8),
    problem: *?[]const u8,
) MetaError!void {
    if (node.findChild(name)) |child| {
        for (child.arguments.items) |arg| {
            const value = arg.getString() orelse return invalid(problem, name ++ " has an argument that is not a string");
            try appendDuped(allocator, values, value);
        }
    }
}

/// Append a string to a buffer, escaping KDL special characters.
fn appendEscaped(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) MetaError!void {
    for (value) |c| {
        if (c == '"') {
            buffer.appendSlice(allocator, "\\\"") catch return MetaError.OutOfMemory;
        } else if (c == '\\') {
            buffer.appendSlice(allocator, "\\\\") catch return MetaError.OutOfMemory;
        } else {
            buffer.append(allocator, c) catch return MetaError.OutOfMemory;
        }
    }
}

/// Read the metadata of the package at `dir_path`. A package without a
/// `meta.kdl` has empty metadata. Any failure is recorded with the file's path
/// and what is wrong with it.
pub fn readFile(ctx: *Context, dir_path: []const u8) MetaError!Data {
    const allocator = ctx.allocator;
    const meta_path = std.fs.path.join(allocator, &.{ dir_path, manifest.META_KDL_FILENAME }) catch {
        return MetaError.OutOfMemory;
    };
    defer allocator.free(meta_path);

    const io = path.currentIo();
    const file = path.openExistingFile(meta_path) catch |err| {
        if (err == error.FileNotFound) return Data.init(allocator);
        return fsFailure(ctx, err, meta_path, "open the package metadata");
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| return fsFailure(ctx, err, meta_path, "examine the package metadata");
    if (stat.size > max_file_size) {
        return ctx.failFmt(MetaError.InvalidInput, meta_path, "the package metadata is larger than {d} bytes", .{max_file_size});
    }

    const buffer = allocator.alloc(u8, @intCast(stat.size)) catch {
        return MetaError.OutOfMemory;
    };
    defer allocator.free(buffer);

    const bytes_read = file.readPositionalAll(io, buffer, 0) catch |err| return fsFailure(ctx, err, meta_path, "read the package metadata");
    if (bytes_read != stat.size) {
        return ctx.fail(MetaError.FileSystem, meta_path, "the package metadata changed while it was being read");
    }

    var problem: ?[]const u8 = null;
    return Data.parseDetailed(allocator, buffer, &problem) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseError => return ctx.failFmt(err, meta_path, "the package metadata is not valid KDL ({s})", .{problem orelse @errorName(err)}),
        else => return ctx.failFmt(err, meta_path, "the package metadata is not valid: {s}", .{problem orelse @errorName(err)}),
    };
}

/// The MetaError for a failed file operation on `subject`, recording what
/// was being done and why it failed.
fn fsFailure(ctx: *Context, err: anyerror, subject: []const u8, comptime doing: []const u8) MetaError {
    return ctx.failFmt(@as(MetaError, switch (err) {
        error.OutOfMemory => MetaError.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => MetaError.PermissionDenied,
        else => MetaError.FileSystem,
    }), subject, "failed to " ++ doing ++ " ({s})", .{@errorName(err)});
}

pub fn writeFile(ctx: *Context, dir_path: []const u8, pkg_meta: *const Data) MetaError!void {
    const allocator = ctx.allocator;
    const io = path.currentIo();
    const content = try pkg_meta.encode(allocator);
    defer allocator.free(content);

    if (content.len == 0) {
        return;
    }

    const meta_dir_path = std.fs.path.join(allocator, &.{ dir_path, manifest.META_DIR }) catch {
        return MetaError.OutOfMemory;
    };
    defer allocator.free(meta_dir_path);
    path.ensureDirExists(meta_dir_path) catch |err| return fsFailure(ctx, err, meta_dir_path, "create the metadata directory");

    const meta_path = std.fs.path.join(allocator, &.{ dir_path, manifest.META_KDL_FILENAME }) catch {
        return MetaError.OutOfMemory;
    };
    defer allocator.free(meta_path);

    const file = std.Io.Dir.createFileAbsolute(io, meta_path, .{}) catch |err| return fsFailure(ctx, err, meta_path, "create meta.kdl");
    defer file.close(io);

    file.writeStreamingAll(io, content) catch |err| return fsFailure(ctx, err, meta_path, "write meta.kdl");
}

// Tests

test "Data encode empty" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    try std.testing.expectEqualStrings("", encoded);
}

test "Data encode with dependencies" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    try meta.addDependency(.elf_needed, "libc.so");
    try meta.addDependency(.elf_needed, "libz.so.1");
    try meta.addDependency(.elf_interpreter, "/lib/ld-musl-x86_64.so.1");

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    const expected =
        \\dependencies {
        \\    elf-needed "libc.so"
        \\    elf-needed "libz.so.1"
        \\    elf-interpreter "/lib/ld-musl-x86_64.so.1"
        \\}
        \\
    ;

    try std.testing.expectEqualStrings(expected, encoded);
}

test "Data encode with provisions" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    try meta.addProvision(.elf_soname, "libfoo.so.1");
    try meta.addProvision(.bin, "myprogram");

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    const expected =
        \\provisions {
        \\    elf-soname "libfoo.so.1"
        \\    bin "myprogram"
        \\}
        \\
    ;

    try std.testing.expectEqualStrings(expected, encoded);
}

test "Data encode with both" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    try meta.addDependency(.elf_needed, "libc.so");
    try meta.addProvision(.bin, "test");

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    const expected =
        \\dependencies {
        \\    elf-needed "libc.so"
        \\}
        \\
        \\provisions {
        \\    bin "test"
        \\}
        \\
    ;

    try std.testing.expectEqualStrings(expected, encoded);
}

test "Data parse roundtrip" {
    const allocator = std.testing.allocator;

    const input =
        \\dependencies {
        \\    elf-needed "libc.so"
        \\    elf-interpreter "/lib/ld-musl-x86_64.so.1"
        \\}
        \\
        \\provisions {
        \\    elf-soname "libfoo.so.1"
        \\    bin "myprogram"
        \\}
        \\
    ;

    var meta = try Data.parse(allocator, input);
    defer meta.deinit();

    try std.testing.expectEqual(@as(usize, 2), meta.dependencies.items.len);
    try std.testing.expectEqual(@as(usize, 2), meta.provisions.items.len);

    try std.testing.expectEqual(DependencyType.elf_needed, meta.dependencies.items[0].dep_type);
    try std.testing.expectEqualStrings("libc.so", meta.dependencies.items[0].value);

    try std.testing.expectEqual(DependencyType.elf_interpreter, meta.dependencies.items[1].dep_type);
    try std.testing.expectEqualStrings("/lib/ld-musl-x86_64.so.1", meta.dependencies.items[1].value);

    try std.testing.expectEqual(ProvisionType.elf_soname, meta.provisions.items[0].prov_type);
    try std.testing.expectEqualStrings("libfoo.so.1", meta.provisions.items[0].value);

    try std.testing.expectEqual(ProvisionType.bin, meta.provisions.items[1].prov_type);
    try std.testing.expectEqualStrings("myprogram", meta.provisions.items[1].value);
}

test "service log targets survive a metadata roundtrip" {
    const allocator = std.testing.allocator;
    for (std.enums.values(ServiceType)) |service_type| for (std.enums.values(LogTarget)) |target| {
        var meta = Data.init(allocator);
        defer meta.deinit();
        var service = Service.init(allocator);
        service.name = try allocator.dupe(u8, "worker");
        service.service_type = service_type;
        service.log = target;
        try meta.services.append(allocator, service);

        const encoded = try meta.encode(allocator);
        defer allocator.free(encoded);
        var parsed = try Data.parse(allocator, encoded);
        defer parsed.deinit();
        try std.testing.expectEqual(target, parsed.services.items[0].log);
    };
}

test "a readiness variable survives a metadata roundtrip and a copy" {
    const allocator = std.testing.allocator;
    var source = Service.init(allocator);
    defer source.deinit(allocator);
    source.name = try allocator.dupe(u8, "worker");
    source.ready_notification = try (Readiness{ .variable = "READY_FD" }).dupe(allocator);

    var meta = Data.init(allocator);
    defer meta.deinit();
    try meta.addService(source);
    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);
    var parsed = try Data.parse(allocator, encoded);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("READY_FD", parsed.services.items[0].ready_notification.?.variable);
}

test "service metadata from older releases keeps its log meaning" {
    const allocator = std.testing.allocator;
    var parsed = try Data.parse(allocator,
        \\services {
        \\    service "a" { type "daemon"; log true; }
        \\    service "b" { type "daemon"; log false; }
        \\    service "c" { type "daemon"; }
        \\    service "d" { type "oneshot"; }
        \\}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(LogTarget.file, parsed.services.items[0].log);
    try std.testing.expectEqual(LogTarget.none, parsed.services.items[1].log);
    try std.testing.expectEqual(LogTarget.file, parsed.services.items[2].log);
    try std.testing.expectEqual(LogTarget.none, parsed.services.items[3].log);
}

test "Data service metadata roundtrip" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    var service = Service.init(allocator);
    service.name = try allocator.dupe(u8, "ntpd");
    service.service_type = .daemon;
    service.ready_notification = .{ .fd = 3 };
    service.essential = true;
    service.log = .none;
    try service.command.append(allocator, try allocator.dupe(u8, "/usr/bin/ntpd"));
    try service.command.append(allocator, try allocator.dupe(u8, "-n"));
    try service.depends_on.append(allocator, try allocator.dupe(u8, "sysinit"));
    try service.waits_for.append(allocator, try allocator.dupe(u8, "network"));
    try meta.services.append(allocator, service);

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    var parsed = try Data.parse(allocator, encoded);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.services.items.len);
    const parsed_service = parsed.services.items[0];
    try std.testing.expectEqualStrings("ntpd", parsed_service.name);
    try std.testing.expectEqual(ServiceType.daemon, parsed_service.service_type);
    try std.testing.expectEqual(@as(i64, 3), parsed_service.ready_notification.?.fd);
    try std.testing.expect(parsed_service.essential);
    try std.testing.expectEqual(LogTarget.none, parsed_service.log);
    try std.testing.expectEqual(@as(usize, 2), parsed_service.command.items.len);
    try std.testing.expectEqualStrings("/usr/bin/ntpd", parsed_service.command.items[0]);
    try std.testing.expectEqualStrings("-n", parsed_service.command.items[1]);
    try std.testing.expectEqual(@as(usize, 1), parsed_service.depends_on.items.len);
    try std.testing.expectEqualStrings("sysinit", parsed_service.depends_on.items[0]);
    try std.testing.expectEqual(@as(usize, 1), parsed_service.waits_for.items.len);
    try std.testing.expectEqualStrings("network", parsed_service.waits_for.items[0]);
}

test "Data parse empty input" {
    const allocator = std.testing.allocator;

    var meta = try Data.parse(allocator, "");
    defer meta.deinit();

    try std.testing.expectEqual(@as(usize, 0), meta.dependencies.items.len);
    try std.testing.expectEqual(@as(usize, 0), meta.provisions.items.len);
}

test "Data encode escapes quotes" {
    const allocator = std.testing.allocator;

    var meta = Data.init(allocator);
    defer meta.deinit();

    try meta.addDependency(.elf_needed, "lib\"test\".so");

    const encoded = try meta.encode(allocator);
    defer allocator.free(encoded);

    try std.testing.expect(std.mem.indexOf(u8, encoded, "lib\\\"test\\\".so") != null);
}

test "Data dependency version constraint roundtrip" {
    const allocator = std.testing.allocator;

    var meta_obj = Data.init(allocator);
    defer meta_obj.deinit();

    try meta_obj.addDependencyWithConstraint(.elf_needed, "libfoo", ">=1.2,<2.0");
    try meta_obj.addDependency(.elf_interpreter, "/lib/ld-musl-x86_64.so.1");

    const encoded = try meta_obj.encode(allocator);
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "version=\">=1.2,<2.0\"") != null);

    var parsed = try Data.parse(allocator, encoded);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.dependencies.items.len);
    try std.testing.expectEqualStrings("libfoo", parsed.dependencies.items[0].value);
    try std.testing.expect(parsed.dependencies.items[0].version_constraint != null);
    try std.testing.expectEqualStrings(">=1.2,<2.0", parsed.dependencies.items[0].version_constraint.?);
    try std.testing.expect(parsed.dependencies.items[1].version_constraint == null);
}

test "Data encode and parse split-runtime dependency" {
    const allocator = std.testing.allocator;

    var meta_obj = Data.init(allocator);
    defer meta_obj.deinit();

    try meta_obj.addDependencyWithConstraint(.split_runtime, "libssl-3", "=3.6.1-4");

    const encoded = try meta_obj.encode(allocator);
    defer allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "split-runtime \"libssl-3\" version=\"=3.6.1-4\"") != null);

    var parsed = try Data.parse(allocator, encoded);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.dependencies.items.len);
    try std.testing.expectEqual(DependencyType.split_runtime, parsed.dependencies.items[0].dep_type);
    try std.testing.expectEqualStrings("libssl-3", parsed.dependencies.items[0].value);
    try std.testing.expect(parsed.dependencies.items[0].version_constraint != null);
    try std.testing.expectEqualStrings("=3.6.1-4", parsed.dependencies.items[0].version_constraint.?);
}

test "Data generation realizer metadata roundtrip" {
    const allocator = std.testing.allocator;
    var value = Data.init(allocator);
    defer value.deinit();

    var realizer = Realizer.init();
    realizer.name = try allocator.dupe(u8, "glib-schemas");
    try realizer.inputs.append(allocator, try allocator.dupe(u8, "usr/share/glib-2.0/schemas/*.xml"));
    try realizer.inputs.append(allocator, try allocator.dupe(u8, "!usr/share/glib-2.0/schemas/ignored.xml"));
    try realizer.command.append(allocator, try allocator.dupe(u8, "/usr/bin/glib-compile-schemas"));
    try realizer.command.append(allocator, try allocator.dupe(u8, "usr/share/glib-2.0/schemas"));
    try value.realizers.append(allocator, realizer);

    const encoded = try value.encode(allocator);
    defer allocator.free(encoded);
    var parsed = try Data.parse(allocator, encoded);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.realizers.items.len);
    const parsed_realizer = parsed.realizers.items[0];
    try std.testing.expectEqualStrings("glib-schemas", parsed_realizer.name);
    try std.testing.expectEqualStrings("usr/share/glib-2.0/schemas/*.xml", parsed_realizer.inputs.items[0]);
    try std.testing.expectEqualStrings("!usr/share/glib-2.0/schemas/ignored.xml", parsed_realizer.inputs.items[1]);
    try std.testing.expectEqualStrings("/usr/bin/glib-compile-schemas", parsed_realizer.command.items[0]);
    try std.testing.expectEqualStrings("usr/share/glib-2.0/schemas", parsed_realizer.command.items[1]);
}

fn sweepAddService(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    var source = Service.init(std.testing.allocator);
    defer source.deinit(std.testing.allocator);
    source.name = try std.testing.allocator.dupe(u8, "svc");
    try source.command.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "/bin/a"));
    try source.command.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "-x"));
    try source.up.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "/bin/up"));
    try source.down.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "/bin/down"));
    try source.depends_on.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "dep"));
    try source.waits_for.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "other"));
    source.ready_notification = try (Readiness{ .variable = "READY_FD" }).dupe(std.testing.allocator);

    var data = Data.init(allocator);
    defer data.deinit();
    data.addService(source) catch return error.OutOfMemory;
}

test "addService releases its allocations on every failure point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepAddService, .{});
}

fn sweepAddRealizer(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    var source = Realizer.init();
    defer source.deinit(std.testing.allocator);
    source.name = try std.testing.allocator.dupe(u8, "r");
    try source.inputs.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "a/*.xml"));
    try source.inputs.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "b"));
    try source.command.append(std.testing.allocator, try std.testing.allocator.dupe(u8, "/bin/tool"));

    var data = Data.init(allocator);
    defer data.deinit();
    data.addRealizer(source) catch return error.OutOfMemory;
}

test "addRealizer releases its allocations on every failure point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepAddRealizer, .{});
}

fn sweepRecipeMetadata(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    var data = Data.init(allocator);
    defer data.deinit();
    data.populateRecipeMetadata(
        "a description",
        "https://example.org/pkg",
        &.{ "MIT", "BSD-3-Clause" },
        &.{ "https://example.org/a.tar.xz", "https://example.org/b.patch" },
    ) catch return error.OutOfMemory;
}

test "populateRecipeMetadata releases its allocations on every failure point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sweepRecipeMetadata, .{});
}

test "a repeated description or url replaces the earlier value without leaking it" {
    const allocator = std.testing.allocator;
    var data = try Data.parse(allocator,
        \\metadata {
        \\    description "first"
        \\    url "https://example.org/first"
        \\    description "second"
        \\    url "https://example.org/second"
        \\}
        \\
    );
    defer data.deinit();
    try std.testing.expectEqualStrings("second", data.description.?);
    try std.testing.expectEqualStrings("https://example.org/second", data.url.?);

    try data.populateRecipeMetadata("third", "https://example.org/third", &.{}, &.{});
    try std.testing.expectEqualStrings("third", data.description.?);
    try std.testing.expectEqualStrings("https://example.org/third", data.url.?);
}

test "package metadata that does not fit on the disk says so" {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    const io = path.currentIo();
    try test_env.tmp.dir.createDirPath(io, ".mere");
    try test_env.tmp.dir.symLink(io, "/dev/full", ".mere/meta.kdl", .{});
    var data = Data.init(ctx.allocator);
    defer data.deinit();
    try data.addDependency(.elf_needed, "libc.so");
    try std.testing.expectError(error.FileSystem, writeFile(ctx, test_env.path, &data));
    try errors.expectExplained(ctx, error.FileSystem, .{ .subject = ".mere/meta.kdl", .details = "NoSpaceLeft" });
}

test "package metadata that cannot be used says why" {
    var env = try @import("test_helpers.zig").createTestEnv();
    defer {
        env.cleanup();
        std.testing.allocator.destroy(env);
    }
    const ctx = &env.ctx;
    const io = path.currentIo();

    // A package may have no metadata, which is no failure.
    var none = try readFile(ctx, env.path);
    none.deinit();
    try std.testing.expect(ctx.diagnostic_context == null);

    try env.tmp.dir.createDirPath(io, ".mere/meta.kdl");
    try std.testing.expectError(MetaError.FileSystem, readFile(ctx, env.path));
    try errors.expectExplained(ctx, MetaError.FileSystem, .{ .subject = ".mere/meta.kdl", .details = "(IsDir)" });
    try env.tmp.dir.deleteDir(io, ".mere/meta.kdl");

    const Case = struct { data: []const u8, err: MetaError, details: []const u8 };
    for ([_]Case{
        .{ .data = "dependencies {", .err = MetaError.ParseError, .details = "not valid KDL" },
        .{ .data = "services { service { type \"daemon\"; }; }", .err = MetaError.InvalidInput, .details = "a service has no name" },
        .{ .data = "services { service \"a\"; }", .err = MetaError.InvalidInput, .details = "a service has no known type" },
        .{ .data = "services { service \"a\" { type \"cron\"; }; }", .err = MetaError.InvalidInput, .details = "a service has no known type" },
        .{ .data = "services { service \"a\" { type \"daemon\"; log \"syslog\"; }; }", .err = MetaError.InvalidInput, .details = "a service has no known log target" },
        .{ .data = "services { service \"a\" { type \"daemon\"; ready-notification \"a b\"; }; }", .err = MetaError.InvalidInput, .details = "a service has no known ready-notification" },
        .{ .data = "services { service \"a\" { type \"daemon\"; command 7; }; }", .err = MetaError.InvalidInput, .details = "command has an argument that is not a string" },
        .{ .data = "realizers { realizer; }", .err = MetaError.InvalidInput, .details = "a realizer has no name" },
        .{ .data = "realizers { realizer \"r\"; }", .err = MetaError.InvalidInput, .details = "a realizer needs inputs and a command" },
    }) |case| {
        try env.tmp.dir.writeFile(io, .{ .sub_path = ".mere/meta.kdl", .data = case.data });
        try std.testing.expectError(case.err, readFile(ctx, env.path));
        try errors.expectExplained(ctx, case.err, .{ .subject = ".mere/meta.kdl", .details = case.details });
    }

    const large = try env.tmp.dir.createFile(io, ".mere/meta.kdl", .{});
    defer large.close(io);
    try large.setLength(io, 1024 * 1024 + 1);
    try std.testing.expectError(MetaError.InvalidInput, readFile(ctx, env.path));
    try errors.expectExplained(ctx, MetaError.InvalidInput, .{ .subject = ".mere/meta.kdl", .details = "larger than" });
}
