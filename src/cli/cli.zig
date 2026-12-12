const std = @import("std");
const mere = @import("mere");
const types = @import("types.zig");
const payload = @import("payload.zig");
const parser = @import("parser.zig");
const help = @import("help.zig");
const command = @import("command.zig");
const suggest = @import("suggest.zig");
const MereError = mere.errors.MereError;
const path = mere.path;

/// Main CLI coordinator
pub const CLI = struct {
    allocator: std.mem.Allocator,
    program_name: []const u8,
    global_flags: []const types.Flag,
    registry: command.CommandRegistry,
    arg_parser: parser.ArgumentParser,
    help_formatter: help.HelpFormatter,
    /// Where requested help is written. Null means stdout; tests point it at
    /// a buffer to check what a command printed there.
    help_out: ?*std.Io.Writer = null,

    pub fn init(allocator: std.mem.Allocator, program_name: []const u8, global_flags: []const types.Flag) CLI {
        return CLI{
            .allocator = allocator,
            .program_name = program_name,
            .global_flags = global_flags,
            .registry = command.CommandRegistry.init(allocator),
            .arg_parser = parser.ArgumentParser.init(allocator, global_flags),
            .help_formatter = help.HelpFormatter.init(allocator, program_name),
        };
    }

    pub fn deinit(self: *CLI) void {
        self.registry.deinit();
    }

    /// Register a command
    pub fn registerCommand(self: *CLI, cmd: *const command.Command) !void {
        try self.registry.register(cmd);
    }

    /// Set the root command
    pub fn setRootCommand(self: *CLI, cmd: *const command.Command) void {
        self.registry.setRoot(cmd);
    }

    /// Execute the CLI with given arguments
    pub fn execute(self: *CLI, args: []const []const u8, ctx: *mere.Context) u8 {
        // Handle the case where no arguments are provided - this is a usage error
        if (args.len < 2) {
            self.showRootHelp() catch {};
            return 2; // Usage error
        }

        // Check for version request before parsing
        if (self.isVersionRequest(args)) {
            return self.handleVersionRequest();
        }

        // First, check for help requests before parsing
        if (self.isHelpRequest(args)) {
            return self.handleHelpRequest(args);
        }

        // Pre-scan to extract global flags and handle -- sentinel
        var prescan_result = prescanGlobalFlags(self.allocator, args[1..], self.global_flags) catch |err| {
            return self.reportPrescanError(ctx, err, args[1..]);
        };
        defer prescan_result.deinit(self.allocator);

        // Apply global flags to context immediately
        if (prescan_result.verbose) {
            ctx.verbose = true;
        }

        // Parse arguments using filtered args (without global flags)
        var parse_args_with_program = std.ArrayList([]const u8).empty;
        defer parse_args_with_program.deinit(self.allocator);
        parse_args_with_program.append(self.allocator, args[0]) catch {
            emitFormattedCliError(ctx, null, MereError.OutOfMemory, null);
            return command.exitCodeForError(MereError.OutOfMemory);
        };
        for (prescan_result.filtered_args) |arg| {
            parse_args_with_program.append(self.allocator, arg) catch {
                emitFormattedCliError(ctx, null, MereError.OutOfMemory, null);
                return command.exitCodeForError(MereError.OutOfMemory);
            };
        }

        var inferred_command_path = self.inferCommandPath(parse_args_with_program.items) catch |err| {
            emitFormattedCliError(ctx, null, err, null);
            return command.exitCodeForError(err);
        };
        defer inferred_command_path.deinit(self.allocator);

        var parsed_args = self.parseArgs(parse_args_with_program.items) catch |err| {
            // A flag can only be judged against a command that exists, so an
            // unknown command is the error to report even when a flag failed too.
            if (self.registry.findCommand(inferred_command_path.items) == null) {
                return self.reportUnknownCommand(ctx, inferred_command_path.items);
            }
            return self.reportParseError(ctx, err, inferred_command_path.items);
        };
        defer parsed_args.deinit();

        // Store verbose flag in parsed_args for consistency
        if (prescan_result.verbose) {
            parsed_args.global_flags.put("verbose", types.FlagValue{ .bool = true }) catch {
                emitFormattedCliError(ctx, commandPhase(parsed_args.command_path), MereError.OutOfMemory, null);
                return command.exitCodeForError(MereError.OutOfMemory);
            };
        }
        if (prescan_result.no_color) {
            parsed_args.global_flags.put("no-color", types.FlagValue{ .bool = true }) catch {
                emitFormattedCliError(ctx, commandPhase(parsed_args.command_path), MereError.OutOfMemory, null);
                return command.exitCodeForError(MereError.OutOfMemory);
            };
        }

        // Handle case where no command was specified - this is a usage error
        if (parsed_args.command_path.len == 0) {
            self.showRootHelp() catch {};
            return 2; // Usage error
        }

        // Find and execute the command
        const cmd = self.registry.findCommand(parsed_args.command_path) orelse {
            return self.reportUnknownCommand(ctx, parsed_args.command_path);
        };

        return self.executeCommand(cmd, &parsed_args, ctx);
    }

    /// Result of global flag pre-scan
    pub const PrescanResult = struct {
        verbose: bool,
        no_color: bool,
        root: ?[]const u8,
        filtered_args: []const []const u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *PrescanResult, allocator: std.mem.Allocator) void {
            _ = self.allocator;
            allocator.free(self.filtered_args);
        }
    };

    /// Pre-scan arguments to extract global flags and handle -- sentinel.
    /// This allows global flags to appear anywhere before --.
    pub fn prescanGlobalFlags(
        allocator: std.mem.Allocator,
        args: []const []const u8,
        global_flags: []const types.Flag,
    ) MereError!PrescanResult {
        var verbose = false;
        var no_color = false;
        var root: ?[]const u8 = null;
        var filtered = std.ArrayList([]const u8).empty;
        defer filtered.deinit(allocator);

        var seen_command_token = false;
        var i: usize = 0;

        while (i < args.len) {
            const arg = args[i];

            // Handle -- sentinel: stop processing flags, keep rest as-is
            if (std.mem.eql(u8, arg, "--")) {
                try filtered.append(allocator, arg);
                i += 1;
                while (i < args.len) : (i += 1) {
                    try filtered.append(allocator, args[i]);
                }
                break;
            }

            // Check for --flag=value style for global flags
            if (std.mem.startsWith(u8, arg, "--")) {
                if (std.mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
                    const flag_name = arg[2..eq_pos];
                    const value = arg[eq_pos + 1 ..];
                    if (findGlobalFlagByName(global_flags, flag_name)) |flag| {
                        if (flag.flag_type == .string) {
                            if (std.mem.eql(u8, flag.name, "root")) root = value;
                            i += 1;
                            continue;
                        }
                    }
                }
            }

            if (findGlobalFlag(global_flags, arg)) |flag| {
                if (flag.flag_type == .bool) {
                    if (std.mem.eql(u8, flag.name, "verbose")) verbose = true;
                    if (std.mem.eql(u8, flag.name, "no-color")) no_color = true;
                    i += 1;
                    continue;
                }
                // String-valued global flag: consume next argument as value
                if (flag.flag_type == .string) {
                    i += 1;
                    if (i >= args.len) return MereError.MissingArgument;
                    if (std.mem.eql(u8, flag.name, "root")) root = args[i];
                    i += 1;
                    continue;
                }
                return MereError.InvalidInput;
            }

            // Check for short flag with value: -r/path
            if (arg.len > 2 and arg[0] == '-' and arg[1] != '-') {
                const short = arg[1];
                if (findGlobalFlagByShort(global_flags, short)) |flag| {
                    if (flag.flag_type == .string) {
                        if (std.mem.eql(u8, flag.name, "root")) root = arg[2..];
                        i += 1;
                        continue;
                    }
                }
            }

            // Check for unknown global flags (only before first command token)
            if (!seen_command_token and std.mem.startsWith(u8, arg, "-")) {
                return MereError.InvalidInput;
            }

            // Non-flag token: mark that we've seen command start
            if (!std.mem.startsWith(u8, arg, "-")) {
                seen_command_token = true;
            }

            // Keep this token for command parsing
            try filtered.append(allocator, arg);
            i += 1;
        }

        return PrescanResult{
            .verbose = verbose,
            .no_color = no_color,
            .root = root,
            .filtered_args = try allocator.dupe([]const u8, filtered.items),
            .allocator = allocator,
        };
    }

    /// Parse command-line arguments
    fn parseArgs(self: *CLI, args: []const []const u8) MereError!types.ParsedArgs {
        // For parsing, we need to determine which flags belong to which command
        // First, let's identify the command path
        var command_path = std.ArrayList([]const u8).empty;
        defer command_path.deinit(self.allocator);

        var i: usize = 1; // Skip program name
        while (i < args.len) {
            const arg = args[i];
            if (std.mem.startsWith(u8, arg, "-")) {
                break; // Found a flag, stop looking for command parts
            }
            try command_path.append(self.allocator, arg);
            i += 1;

            // Check if this forms a valid command path
            const cmd = self.registry.findCommand(command_path.items);
            if (cmd != null and cmd.?.subcommands.count() == 0) {
                // This is a leaf command, stop here
                break;
            }
        }

        // Find the command to get its flags
        const cmd = self.registry.findCommand(command_path.items);
        const cmd_flags = if (cmd) |c| c.meta.flags else &[_]types.Flag{};

        // Parse arguments, but skip the command parts that were already identified
        const start_index = 1 + command_path.items.len;
        const remaining_args = if (start_index < args.len) args[start_index..] else &[_][]const u8{};
        const passthrough_index = for (remaining_args, 0..) |arg, idx| {
            if (std.mem.eql(u8, arg, "--")) break idx;
        } else null;
        const parser_args = if (passthrough_index) |idx| remaining_args[0..idx] else remaining_args;
        const passthrough_args = if (passthrough_index) |idx| remaining_args[idx + 1 ..] else &[_][]const u8{};

        // Create a new args array with program name + remaining args for the parser
        var parse_args = std.ArrayList([]const u8).empty;
        defer parse_args.deinit(self.allocator);
        try parse_args.append(self.allocator, args[0]); // Keep program name
        for (parser_args) |arg| {
            try parse_args.append(self.allocator, arg);
        }

        var parsed = try self.arg_parser.parse(parse_args.items, cmd_flags);

        // Set the command path on the parsed args
        if (command_path.items.len > 0) {
            parsed.command_path = try self.allocator.dupe([]const u8, command_path.items);
        }
        if (passthrough_args.len > 0) {
            parsed.passthrough = try self.allocator.dupe([]const u8, passthrough_args);
        }

        return parsed;
    }

    /// Execute a specific command
    fn executeCommand(self: *CLI, cmd: *const command.Command, args: *const types.ParsedArgs, ctx: *mere.Context) u8 {
        // Check if this command has subcommands but no positional arguments were provided
        if (cmd.subcommands.count() > 0 and args.positional.len == 0 and cmd.meta.args.len == 0) {
            // This command has subcommands but none was specified - show help and return usage error
            self.showCommandHelp(cmd, args.command_path) catch {};
            return 2; // Usage error
        }

        if (cmd.firstMissingArg(args)) |arg| {
            return self.usageError(ctx, args.command_path, null, "missing required argument <{s}>", .{arg.name});
        }
        if (cmd.firstMissingFlag(args)) |flag| {
            return self.usageError(ctx, args.command_path, null, "missing required option --{s}", .{flag.name});
        }

        // Execute the command. This is the final error boundary: handlers may
        // return a CommandResult themselves, but any propagated MereError still
        // receives the same diagnostic formatting and exit-code mapping.
        var diagnostic_message: ?[]const u8 = null;
        defer if (diagnostic_message) |message| ctx.allocator.free(message);
        var result = cmd.handler(ctx, args) catch |err| blk: {
            const failure = command.errorResult(ctx, err, null) catch {
                emitFormattedCliError(ctx, commandPhase(args.command_path), err, null);
                return command.exitCodeForError(err);
            };
            diagnostic_message = failure.message;
            break :blk failure;
        };

        // A successful command's message is its result and goes to stdout;
        // a failure goes to stderr with everything else.
        if (result.payload) |*data| {
            defer data.deinit(ctx.allocator);
            std.debug.assert(result.message == null and result.segments == null);
            payload.renderHuman(ctx, commandPhase(args.command_path), data);
        } else if (result.segments) |segments| {
            if (result.success) {
                mere.ui.emit.resultSegments(ctx, commandPhase(args.command_path), segments);
            } else {
                mere.ui.emit.logSegmentsSeverity(ctx, commandPhase(args.command_path), .err, segments);
            }
        } else if (result.message) |msg| {
            if (result.success) {
                mere.ui.emit.resultLine(ctx, commandPhase(args.command_path), msg);
            } else {
                const error_segments = [_]mere.ui.Segment{
                    .{ .text = "error", .kind = .err },
                    .{ .text = ": ", .kind = .normal },
                    .{ .text = msg, .kind = .normal },
                };
                mere.ui.emit.logSegmentsSeverity(ctx, commandPhase(args.command_path), .err, &error_segments);
            }
        } else if (!result.success) {
            // Every failure gets exactly one error line, even from a handler
            // that reported nothing, so a non-zero exit is never silent.
            var name_buf: [128]u8 = undefined;
            const name = joinCommandPath(&name_buf, args.command_path);
            mere.ui.emit.logFmtSeverity(ctx, commandPhase(args.command_path), .err, "error: {s} failed", .{name});
        }

        if (!result.success) {
            for (result.notes) |note| {
                mere.ui.emit.logFmtSeverity(ctx, commandPhase(args.command_path), .err, "  {s}", .{note});
            }
        }
        return result.exit_code;
    }

    /// Report a usage error on stderr: what was wrong, the nearest valid
    /// alternative when one is close, the usage line, and where to get help.
    /// Help text itself stays off stdout, which carries only what was asked for.
    fn usageError(
        self: *CLI,
        ctx: *mere.Context,
        command_path: []const []const u8,
        suggestion: ?[]const u8,
        comptime fmt: []const u8,
        fmt_args: anytype,
    ) u8 {
        const phase = commandPhase(command_path);
        mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: " ++ fmt, fmt_args);
        if (suggestion) |s| {
            mere.ui.emit.logFmtSeverity(ctx, phase, .err, "did you mean '{s}'?", .{s});
        }

        const invocation = self.invocationText(command_path) catch {
            return 2;
        };
        defer self.allocator.free(invocation);

        if (command_path.len > 0) {
            if (self.registry.findCommand(command_path)) |cmd| {
                if (self.help_formatter.formatUsage(command_path, cmd.meta.args, cmd.meta.flags, self.global_flags, cmd.subcommands.count() > 0)) |usage| {
                    defer self.allocator.free(usage);
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, usage);
                } else |_| {}
            }
        }
        mere.ui.emit.logFmtSeverity(ctx, phase, .err, "Run '{s} --help' for more information.", .{invocation});
        return 2;
    }

    /// "mere" followed by the command path, as a user would type it.
    fn invocationText(self: *CLI, command_path: []const []const u8) ![]u8 {
        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(self.allocator);
        try parts.append(self.allocator, self.program_name);
        try parts.appendSlice(self.allocator, command_path);
        return std.mem.join(self.allocator, " ", parts.items);
    }

    /// The first token of `command_path` that names no command, with the
    /// closest valid name at that level when one is close.
    fn reportUnknownCommand(self: *CLI, ctx: *mere.Context, command_path: []const []const u8) u8 {
        const nearest = self.findNearestKnownCommand(command_path);
        const known_path = command_path[0..nearest.path_len];
        const unknown = nearest.unknown_token orelse {
            emitFormattedCliError(ctx, commandPhase(command_path), MereError.InvalidInput, null);
            return 2;
        };

        var names = self.visibleSubcommandNames(nearest.cmd, known_path.len == 0) catch {
            return self.usageError(ctx, known_path, null, "unknown command '{s}'", .{unknown});
        };
        defer names.deinit(self.allocator);
        const suggestion = suggest.closest(unknown, names.items);

        if (known_path.len == 0) {
            return self.usageError(ctx, known_path, suggestion, "unknown command '{s}'", .{unknown});
        }
        const parent = self.invocationText(known_path) catch {
            return self.usageError(ctx, known_path, suggestion, "unknown command '{s}'", .{unknown});
        };
        defer self.allocator.free(parent);
        return self.usageError(ctx, known_path, suggestion, "unknown command '{s}' for '{s}'", .{ unknown, parent });
    }

    fn visibleSubcommandNames(self: *CLI, cmd: ?*const command.Command, top_level: bool) !std.ArrayList([]const u8) {
        var names = std.ArrayList([]const u8).empty;
        errdefer names.deinit(self.allocator);
        if (top_level) {
            const commands = try self.registry.getTopLevelCommands(self.allocator);
            defer self.allocator.free(commands.descriptions);
            defer self.allocator.free(commands.groups);
            defer self.allocator.free(commands.names);
            try names.appendSlice(self.allocator, commands.names);
        } else if (cmd) |c| {
            const subcommands = try c.getSubcommands(self.allocator);
            defer self.allocator.free(subcommands.descriptions);
            defer self.allocator.free(subcommands.groups);
            defer self.allocator.free(subcommands.names);
            try names.appendSlice(self.allocator, subcommands.names);
        }
        return names;
    }

    /// Report a flag the parser rejected, naming it and, for a mistyped long
    /// flag, the closest one the command accepts.
    fn reportParseError(self: *CLI, ctx: *mere.Context, err: MereError, command_path: []const []const u8) u8 {
        const problem = self.arg_parser.problem;
        var token_buf: [72]u8 = undefined;
        const token = typedFlag(&token_buf, problem);

        switch (problem.kind) {
            .none => {
                emitFormattedCliError(ctx, commandPhase(command_path), err, null);
                return 2;
            },
            .unknown_flag => {
                var suggestion_buf: [72]u8 = undefined;
                const suggestion = if (problem.long) |long|
                    self.suggestFlag(&suggestion_buf, long[2..], command_path)
                else
                    null;
                return self.usageError(ctx, command_path, suggestion, "unknown option '{s}'", .{token});
            },
            .missing_value => return self.usageError(ctx, command_path, null, "option '{s}' needs a value", .{token}),
            .unexpected_value => return self.usageError(ctx, command_path, null, "option '{s}' does not take a value", .{token}),
            .invalid_int => return self.usageError(ctx, command_path, null, "option '{s}' expects a whole number, got '{s}'", .{ token, problem.value orelse "" }),
            .value_flag_in_group => return self.usageError(ctx, command_path, null, "option '{s}' takes a value, so it must be last in a group of short options", .{token}),
        }
    }

    /// Report a global option that failed before any command was identified.
    fn reportPrescanError(self: *CLI, ctx: *mere.Context, err: MereError, args: []const []const u8) u8 {
        if (findUnknownGlobalFlag(args, self.global_flags)) |flag| {
            var names = std.ArrayList([]const u8).empty;
            defer names.deinit(self.allocator);
            var suggestion_buf: [72]u8 = undefined;
            var suggestion: ?[]const u8 = null;
            if (std.mem.startsWith(u8, flag, "--")) {
                const name_end = std.mem.indexOfScalar(u8, flag, '=') orelse flag.len;
                for (self.global_flags) |global| names.append(self.allocator, global.name) catch break;
                if (suggest.closest(flag[2..name_end], names.items)) |name| {
                    suggestion = std.mem.print(&suggestion_buf, "--{s}", .{name}) catch null;
                }
            }
            return self.usageError(ctx, &.{}, suggestion, "unknown option '{s}'", .{flag});
        }
        if (err == MereError.MissingArgument and args.len > 0) {
            return self.usageError(ctx, &.{}, null, "option '{s}' needs a value", .{args[args.len - 1]});
        }
        emitFormattedCliError(ctx, null, err, null);
        return 2;
    }

    /// The closest long flag `command_path` accepts, including global flags,
    /// written as "--name" into `buf`.
    fn suggestFlag(self: *CLI, buf: []u8, name: []const u8, command_path: []const []const u8) ?[]const u8 {
        var names = std.ArrayList([]const u8).empty;
        defer names.deinit(self.allocator);
        if (self.registry.findCommand(command_path)) |cmd| {
            for (cmd.meta.flags) |flag| names.append(self.allocator, flag.name) catch return null;
        }
        for (self.global_flags) |flag| names.append(self.allocator, flag.name) catch return null;
        const closest = suggest.closest(name, names.items) orelse return null;
        return std.mem.print(buf, "--{s}", .{closest}) catch null;
    }

    fn typedFlag(buf: []u8, problem: parser.UsageProblem) []const u8 {
        if (problem.long) |long| return long;
        if (problem.short) |short| return std.mem.print(buf, "-{c}", .{short}) catch "-?";
        if (problem.flag) |flag| return std.mem.print(buf, "--{s}", .{flag}) catch flag;
        return "?";
    }

    /// Show help for the root command
    fn showRootHelp(self: *CLI) !void {
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writer(path.currentIo(), &stdout_buffer);
        const stdout = self.help_out orelse &stdout_writer.interface;

        // Get top-level commands
        const commands = try self.registry.getTopLevelCommands(self.allocator);
        defer self.allocator.free(commands.names);
        defer self.allocator.free(commands.descriptions);
        defer self.allocator.free(commands.groups);

        const help_text = try self.help_formatter.formatHelp(
            &[_][]const u8{}, // Empty command path for root
            "Mere package management tool",
            &[_]types.Arg{}, // No args for root
            &[_]types.Flag{}, // No command flags for root
            self.global_flags,
            commands.names,
            commands.descriptions,
            commands.groups,
        );
        defer self.allocator.free(help_text);

        try stdout.writeAll(help_text);
        try stdout.flush();
    }

    /// Show help for a specific command
    fn showCommandHelp(self: *CLI, cmd: *const command.Command, command_path: []const []const u8) !void {
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writer(path.currentIo(), &stdout_buffer);
        const stdout = self.help_out orelse &stdout_writer.interface;

        // Get subcommands
        const subcommands = try cmd.getSubcommands(self.allocator);
        defer self.allocator.free(subcommands.names);
        defer self.allocator.free(subcommands.descriptions);
        defer self.allocator.free(subcommands.groups);

        const help_text = try self.help_formatter.formatHelp(
            command_path,
            cmd.meta.description,
            cmd.meta.args,
            cmd.meta.flags,
            self.global_flags,
            subcommands.names,
            subcommands.descriptions,
            subcommands.groups,
        );
        defer self.allocator.free(help_text);

        try stdout.writeAll(help_text);
        try stdout.flush();
    }

    /// Check if the arguments contain a help request
    fn isHelpRequest(self: *CLI, args: []const []const u8) bool {
        _ = self;
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--")) break;
            if (std.mem.eql(u8, arg, "help") or
                std.mem.eql(u8, arg, "--help") or
                std.mem.eql(u8, arg, "-h"))
            {
                return true;
            }
        }
        return false;
    }

    /// Check if the arguments contain a version request
    fn isVersionRequest(self: *CLI, args: []const []const u8) bool {
        _ = self;
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--")) break;
            if (std.mem.eql(u8, arg, "--version")) {
                return true;
            }
        }
        return false;
    }

    /// Handle version requests
    fn handleVersionRequest(self: *CLI) u8 {
        _ = self;

        var version_buffer: [256]u8 = undefined;
        const version_str = std.mem.print(&version_buffer, "mere {s}\n", .{command.build_zon.version}) catch return 1;

        var stdout_buffer: [1024]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writer(path.currentIo(), &stdout_buffer);
        stdout_writer.interface.writeAll(version_str) catch return 1;
        stdout_writer.interface.flush() catch return 1;
        return 0;
    }

    /// Handle help requests by determining the correct context
    fn handleHelpRequest(self: *CLI, args: []const []const u8) u8 {
        var command_path = self.inferHelpCommandPath(args) catch {
            self.showRootHelp() catch {};
            return 0;
        };
        defer command_path.deinit(self.allocator);

        if (command_path.items.len == 0) {
            // Root help
            self.showRootHelp() catch {};
            return 0;
        }

        // Find the command and show its help
        const cmd = self.registry.findCommand(command_path.items);
        if (cmd) |c| {
            self.showCommandHelp(c, command_path.items) catch {};
        } else {
            self.showRootHelp() catch {};
        }
        return 0;
    }

    /// Resolve help with the same global flag and command rules as execution.
    fn inferHelpCommandPath(self: *CLI, args: []const []const u8) !CommandPath {
        const help_index = for (args[1..], 1..) |arg, i| {
            if (std.mem.eql(u8, arg, "help") or
                std.mem.eql(u8, arg, "--help") or
                std.mem.eql(u8, arg, "-h")) break i;
        } else args.len;

        var prescan = try prescanGlobalFlags(self.allocator, args[1..help_index], self.global_flags);
        defer prescan.deinit(self.allocator);

        var filtered_args = std.ArrayList([]const u8).empty;
        defer filtered_args.deinit(self.allocator);
        try filtered_args.append(self.allocator, args[0]);
        try filtered_args.appendSlice(self.allocator, prescan.filtered_args);
        return self.inferCommandPath(filtered_args.items);
    }

    const CommandPath = struct {
        items: []const []const u8,

        fn deinit(self: *CommandPath, allocator: std.mem.Allocator) void {
            allocator.free(self.items);
        }
    };

    fn inferCommandPath(self: *CLI, args: []const []const u8) !CommandPath {
        var command_path = std.ArrayList([]const u8).empty;
        defer command_path.deinit(self.allocator);

        var i: usize = 1; // Skip program name
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.startsWith(u8, arg, "-")) break;
            try command_path.append(self.allocator, arg);

            const cmd = self.registry.findCommand(command_path.items);
            if (cmd != null and cmd.?.subcommands.count() == 0) break;
        }

        return CommandPath{ .items = try self.allocator.dupe([]const u8, command_path.items) };
    }

    const NearestCommand = struct {
        cmd: ?*const command.Command,
        path_len: usize,
        unknown_token: ?[]const u8,
    };

    fn findNearestKnownCommand(self: *CLI, command_path: []const []const u8) NearestCommand {
        var nearest = NearestCommand{
            .cmd = self.registry.root_command,
            .path_len = 0,
            .unknown_token = null,
        };

        var i: usize = 1;
        while (i <= command_path.len) : (i += 1) {
            const prefix = command_path[0..i];
            const cmd = self.registry.findCommand(prefix) orelse {
                nearest.unknown_token = command_path[i - 1];
                return nearest;
            };
            nearest.cmd = cmd;
            nearest.path_len = i;
        }

        return nearest;
    }

    fn findGlobalFlag(global_flags: []const types.Flag, arg: []const u8) ?types.Flag {
        if (std.mem.startsWith(u8, arg, "--")) {
            const flag_name = arg[2..];
            for (global_flags) |flag| {
                if (std.mem.eql(u8, flag.name, flag_name)) return flag;
            }
            return null;
        }

        if (arg.len == 2 and arg[0] == '-') {
            const short = arg[1];
            for (global_flags) |flag| {
                if (flag.short != null and flag.short.? == short) return flag;
            }
        }

        return null;
    }

    fn findGlobalFlagByName(global_flags: []const types.Flag, name: []const u8) ?types.Flag {
        for (global_flags) |flag| {
            if (std.mem.eql(u8, flag.name, name)) return flag;
        }
        return null;
    }

    fn findGlobalFlagByShort(global_flags: []const types.Flag, short: u8) ?types.Flag {
        for (global_flags) |flag| {
            if (flag.short != null and flag.short.? == short) return flag;
        }
        return null;
    }

    fn findUnknownGlobalFlag(args: []const []const u8, global_flags: []const types.Flag) ?[]const u8 {
        var seen_command_token = false;
        var i: usize = 0;

        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) break;
            if (!seen_command_token and std.mem.startsWith(u8, arg, "-")) {
                if (findGlobalFlag(global_flags, arg) != null) {
                    // Known bool or exact short flag — skip (value-taking flags
                    // consume the next arg, but this function only checks names).
                    continue;
                }
                // Check --flag=value form
                if (std.mem.startsWith(u8, arg, "--")) {
                    if (std.mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
                        if (findGlobalFlagByName(global_flags, arg[2..eq_pos]) != null) continue;
                    }
                }
                // Check -Xvalue form (short flag with inline value)
                if (arg.len > 2 and arg[0] == '-' and arg[1] != '-') {
                    if (findGlobalFlagByShort(global_flags, arg[1]) != null) continue;
                }
                return arg;
            }
            if (!std.mem.startsWith(u8, arg, "-")) {
                seen_command_token = true;
            }
        }
        return null;
    }

    fn joinCommandPath(buf: []u8, command_path: []const []const u8) []const u8 {
        var writer = std.Io.Writer.fixed(buf);
        writer.writeAll("mere") catch return "command";
        for (command_path) |part| {
            writer.print(" {s}", .{part}) catch return "command";
        }
        return writer.buffered();
    }

    fn commandPhase(command_path: []const []const u8) ?mere.ui.Phase {
        if (command_path.len == 0) return null;
        return std.meta.stringToEnum(mere.ui.Phase, command_path[0]);
    }

    fn emitFormattedCliError(ctx: *mere.Context, phase: ?mere.ui.Phase, err: MereError, context: ?[]const u8) void {
        switch (err) {
            MereError.InvalidInput => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: invalid input: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: invalid input");
                }
            },
            MereError.MissingArgument => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: missing argument for {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: missing required argument");
                }
            },
            MereError.FileSystem => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: file system error: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: file system error");
                }
            },
            MereError.Network => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: network error: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: network error");
                }
            },
            MereError.PermissionDenied => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: permission denied: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: permission denied");
                }
            },
            MereError.CorruptData => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: data corruption: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: data corruption detected");
                }
            },
            MereError.SignatureInvalid => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: invalid signature: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: signature verification failed");
                }
            },
            MereError.OutOfMemory => {
                mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: out of memory");
            },
            MereError.OutOfDisk => {
                mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: insufficient disk space");
            },
            MereError.TooManyFiles => {
                mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: too many open files");
            },
            MereError.Internal => {
                if (context) |value| {
                    mere.ui.emit.logFmtSeverity(ctx, phase, .err, "error: internal error: {s}", .{value});
                } else {
                    mere.ui.emit.logLineSeverity(ctx, phase, .err, "error: internal error");
                }
            },
        }
    }
};

test "help resolves nested commands through global flags" {
    const allocator = std.testing.allocator;
    const flags = [_]types.Flag{
        .{ .name = "root", .short = 'r', .description = "Root", .flag_type = .string },
        .{ .name = "verbose", .short = 'v', .description = "Verbose", .flag_type = .bool },
    };
    var cli = CLI.init(allocator, "mere", &flags);
    defer cli.deinit();
    const handler = struct {
        fn run(_: *mere.Context, _: *const types.ParsedArgs) MereError!types.CommandResult {
            return .{ .success = true };
        }
    }.run;
    var store = command.Command.init(allocator, .{ .name = "store", .description = "Store" }, handler);
    defer store.deinit();
    var verify = command.Command.init(allocator, .{ .name = "verify", .description = "Verify" }, handler);
    defer verify.deinit();
    try store.addSubcommand(&verify);
    try cli.registerCommand(&store);

    const cases = [_][]const []const u8{
        &.{ "mere", "store", "verify", "--help" },
        &.{ "mere", "--root", "/tmp/test", "store", "verify", "--help" },
        &.{ "mere", "--root=/tmp/test", "store", "verify", "-h" },
        &.{ "mere", "-r/tmp/test", "store", "verify", "help" },
        &.{ "mere", "store", "--root", "/tmp/test", "verify", "--help" },
        &.{ "mere", "-v", "store", "verify", "--help" },
        &.{ "mere", "store", "verify", "object", "--help" },
    };
    for (cases) |args| {
        var resolved = try cli.inferHelpCommandPath(args);
        defer resolved.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), resolved.items.len);
        try std.testing.expectEqualStrings("store", resolved.items[0]);
        try std.testing.expectEqualStrings("verify", resolved.items[1]);
    }
    var root = try cli.inferHelpCommandPath(&.{ "mere", "--help" });
    defer root.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), root.items.len);
}
