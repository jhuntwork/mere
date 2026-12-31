const std = @import("std");
const mere = @import("mere");
const types = @import("types.zig");
const payload = @import("payload.zig");
const parser = @import("parser.zig");
const help = @import("help.zig");
const command = @import("command.zig");
const describe = @import("describe.zig");
const suggest = @import("suggest.zig");
const pager = @import("pager.zig");
const topics = @import("topics.zig");
const orientation_view = @import("orientation.zig");
const MereError = mere.errors.MereError;
const path = mere.path;
const emit = mere.ui.emit;

/// Main CLI coordinator
pub const CLI = struct {
    allocator: std.mem.Allocator,
    program_name: []const u8,
    global_flags: []const types.Flag,
    registry: command.CommandRegistry,
    arg_parser: parser.ArgumentParser,
    help_formatter: help.HelpFormatter,
    /// Where requested help and the version are written. Null means stdout;
    /// tests point it at a buffer to check what a command printed there.
    help_out: ?*std.Io.Writer = null,
    /// Where results that do not go through the emitter are written: `--json`
    /// documents and the `describe` document. Null means stdout; `main`
    /// passes the writer the emitter's results use, and tests a buffer.
    result_out: ?*std.Io.Writer = null,
    /// `result_out` is a terminal, so a long raw result such as a diff goes
    /// through a pager.
    result_tty: bool = false,
    /// `result_out`, or stdout, for the invocation being executed.
    out: *std.Io.Writer = undefined,
    json: JsonState = .{},

    /// What `--json` needs to know about the invocation being executed.
    const JsonState = struct {
        enabled: bool = false,
        /// The document has been written, so nothing more goes to stdout.
        written: bool = false,
        /// The command the invocation names, once one has been found.
        command: ?[]const u8 = null,
        command_buf: [128]u8 = undefined,
        /// The last usage error, for the document of an invocation that
        /// failed before any handler ran.
        usage: ?[]const u8 = null,
        usage_buf: [256]u8 = undefined,
    };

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

    /// Execute the CLI with given arguments. Under `--json`, stdout gets
    /// exactly one document, whatever happens. A command whose result cannot
    /// be written to stdout fails, even if its work succeeded.
    pub fn execute(self: *CLI, args: []const []const u8, ctx: *mere.Context) u8 {
        self.json = .{ .enabled = wantsJson(args) };
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(path.currentIo(), &stdout_buffer);
        self.out = self.result_out orelse &stdout_writer.interface;

        const exit_code = self.runToDocument(args, ctx);
        const flushed = self.out.flush();
        if (exit_code == 0) flushed catch return writeFailed(ctx);
        ctx.ignore(flushed, "flushing stdout after a failure, which has been reported");
        return exit_code;
    }

    /// `run`, with a document for a `--json` invocation that wrote none.
    fn runToDocument(self: *CLI, args: []const []const u8, ctx: *mere.Context) u8 {
        const exit_code = self.run(args, ctx);
        if (!self.json.enabled or self.json.written) return exit_code;

        // The invocation failed before a handler ran: an unknown command or
        // flag, a missing argument, or no memory to parse with.
        const code: mere.errors.Code = switch (exit_code) {
            2 => .invalid_input,
            12 => .resources,
            else => .failed,
        };
        const summary = self.json.usage orelse switch (code) {
            .invalid_input => "invalid input",
            .resources => "out of memory",
            else => "failed",
        };
        return self.writeJsonFailure(ctx, null, .{ .code = code, .summary = summary }, if (exit_code == 0) 1 else exit_code, null);
    }

    /// The command `args` (an argv, starting with the program name) would
    /// run, checked as `execute` checks it before running anything: global
    /// flags, the command path, its flags, its required arguments and
    /// options, and `--json` only where the command has a result. Nothing
    /// runs. `error.InvalidInput` for an invocation `execute` refuses.
    pub fn check(self: *CLI, args: []const []const u8) MereError!*const command.Command {
        if (args.len < 2) return MereError.InvalidInput;
        var prescan = try prescanGlobalFlags(self.allocator, args[1..], self.global_flags);
        defer prescan.deinit(self.allocator);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.append(self.allocator, args[0]);
        try argv.appendSlice(self.allocator, prescan.filtered_args);

        var parsed = try self.parseArgs(argv.items);
        defer parsed.deinit();
        const cmd = self.registry.findCommand(parsed.command_path) orelse return MereError.InvalidInput;
        if (refusal(cmd, &parsed, prescan.json) != null) return MereError.InvalidInput;
        return cmd;
    }

    /// Report a failure in setting up, before `execute` can run. Under
    /// `--json` stdout must still carry a document, so it gets one naming
    /// no command. The error line goes to stderr either way. Returns the
    /// exit status: the error code's, or 1 if the document cannot be written.
    pub fn reportSetupFailure(
        ctx: *mere.Context,
        args: []const []const u8,
        out: *std.Io.Writer,
        err: anyerror,
        summary: []const u8,
    ) u8 {
        const code = mere.errors.Code.of(err);
        const exit_code = code.class().exitCode();
        const detail = mere.errors.getUserFriendlyMessage(err);
        emit.logFmtSeverity(ctx, null, .err, "error: {s}: {s}", .{ summary, detail });
        if (!wantsJson(args)) return exit_code;

        const view: payload.ErrorView = .{
            .code = code,
            .class = code.class(),
            .message = summary,
            .subject = null,
            .detail = detail,
            .frames = &.{},
            .hint = null,
        };
        renderFailureDocument(ctx.allocator, out, null, exit_code, view, null) catch |write_err| {
            emit.logFmtSeverity(ctx, null, .err, "error: cannot write to stdout ({s})", .{@errorName(write_err)});
            return 1;
        };
        out.flush() catch |write_err| {
            emit.logFmtSeverity(ctx, null, .err, "error: cannot write to stdout ({s})", .{@errorName(write_err)});
            return 1;
        };
        return exit_code;
    }

    /// Whether the invocation asks for `--json`: the flag anywhere before a
    /// `--`, as global flags may be. It is read before anything else, so that
    /// a failure to parse the rest is reported as a document too.
    pub fn wantsJson(args: []const []const u8) bool {
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--")) return false;
            if (std.mem.eql(u8, arg, "--json")) return true;
        }
        return false;
    }

    fn run(self: *CLI, args: []const []const u8, ctx: *mere.Context) u8 {
        if (args.len < 2) return self.showOrientation(ctx);

        if (self.helpWord(args)) |word| switch (word) {
            // `mere help` alone is the list of commands; under --json the
            // `help` command lists the topics.
            .alone => if (!self.json.enabled) return self.showHelpFor(ctx, &.{}),
            .command => |command_path| {
                var owned = command_path;
                defer owned.deinit(self.allocator);
                if (self.json.enabled) return self.refuseJson(ctx, null, "a command's help");
                // A mistyped subcommand, such as `mere help store verfy`.
                if (self.registry.findCommand(owned.items) == null) return self.reportUnknownCommand(ctx, owned.items);
                return self.showHelpFor(ctx, owned.items);
            },
            .unknown => |name| {
                const closest = self.closestHelpName(name);
                ctx.ignore(closest, "suggesting a topic or command for a mistyped one, which then has no suggestion");
                const suggestion: ?[]const u8 = if (closest) |found| found else |_| null;
                return self.usageError(ctx, &.{"help"}, suggestion, "no help topic or command is named '{s}'; the topics are {s}", .{ name, topics.name_list });
            },
            // The `help` command's handler shows it.
            .topic => {},
        } else {
            // Help and version are text for people.
            if (self.json.enabled and (self.isVersionRequest(args) or self.isHelpRequest(args))) {
                return self.refuseJson(ctx, null, "help and --version");
            }

            // Check for version request before parsing
            if (self.isVersionRequest(args)) {
                return self.handleVersionRequest(ctx);
            }

            // First, check for help requests before parsing
            if (self.isHelpRequest(args)) {
                return self.handleHelpRequest(ctx, args);
            }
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
        if (inferred_command_path.items.len > 0 and self.registry.findCommand(inferred_command_path.items) != null) {
            self.json.command = joinWords(&self.json.command_buf, inferred_command_path.items);
        }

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

        // Only global flags, such as `mere --root /srv/test`. Orientation is
        // text for people; a script names the command it wants.
        if (parsed_args.command_path.len == 0) {
            if (self.json.enabled) return self.usageError(ctx, &.{}, null, "missing command", .{});
            return self.showOrientation(ctx);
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
        json: bool = false,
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
        var json = false;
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
                    if (std.mem.eql(u8, flag.name, "json")) json = true;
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
            .json = json,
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

    /// Why an invocation is refused before its handler runs, if it is.
    const Refusal = union(enum) {
        /// A group named without one of its subcommands.
        missing_subcommand,
        /// `--json` on a command without a result, refused before anything
        /// runs, so such a command never does its work and then has
        /// nothing to write.
        json_unsupported,
        missing_arg: types.Arg,
        missing_flag: types.Flag,
    };

    /// The checks `executeCommand` makes before running a handler, shared
    /// with `check`.
    fn refusal(cmd: *const command.Command, args: *const types.ParsedArgs, json: bool) ?Refusal {
        if (cmd.subcommands.count() > 0 and args.positional.len == 0 and cmd.meta.args.len == 0) return .missing_subcommand;
        if (json and cmd.meta.result == null) return .json_unsupported;
        if (cmd.firstMissingArg(args)) |arg| return .{ .missing_arg = arg };
        if (cmd.firstMissingFlag(args)) |flag| return .{ .missing_flag = flag };
        return null;
    }

    /// Execute a specific command
    fn executeCommand(self: *CLI, cmd: *const command.Command, args: *const types.ParsedArgs, ctx: *mere.Context) u8 {
        if (refusal(cmd, args, self.json.enabled)) |refused| switch (refused) {
            .missing_subcommand => {
                if (self.json.enabled) return self.usageError(ctx, args.command_path, null, "missing subcommand", .{});
                // Show the group's help, as a usage error.
                self.showCommandHelp(cmd, args.command_path) catch |err| {
                    _ = helpFailed(ctx, err);
                    return self.usageError(ctx, args.command_path, null, "missing subcommand", .{});
                };
                return 2;
            },
            .json_unsupported => {
                var name_buf: [128]u8 = undefined;
                return self.refuseJson(ctx, commandPhase(args.command_path), joinCommandPath(&name_buf, args.command_path));
            },
            .missing_arg => |arg| return self.usageError(ctx, args.command_path, null, "missing required argument <{s}>", .{arg.name}),
            .missing_flag => |flag| return self.usageError(ctx, args.command_path, null, "missing required option --{s}", .{flag.name}),
        };

        // Execute the command. This is the final error boundary: handlers may
        // return a CommandResult themselves, but any propagated MereError still
        // receives the same diagnostic formatting and exit-code mapping.
        var diagnostic_message: ?[]const u8 = null;
        defer if (diagnostic_message) |message| ctx.allocator.free(message);
        var result = cmd.handler(ctx, args) catch |err| blk: {
            const failure = command.errorResult(ctx, err, null) catch |none| switch (none) {};
            diagnostic_message = failure.message;
            break :blk failure;
        };

        const phase = commandPhase(args.command_path);
        if (self.json.enabled) return self.finishJson(ctx, cmd, phase, args.command_path, &result);

        // A successful command's message is its result and goes to stdout;
        // a failure goes to stderr with everything else.
        var exit_code = result.exit_code;
        if (result.payload) |*data| {
            defer data.deinit(ctx.allocator);
            std.debug.assert(result.message == null and result.segments == null);
            if (data.* == .surface) {
                describe.writeSurfaceDocument(ctx.allocator, self.out) catch |err| {
                    emit.logFmtSeverity(ctx, phase, .err, "error: internal error: cannot write the description ({s})", .{@errorName(err)});
                    exit_code = 1;
                };
            } else if (payload.rawHuman(data)) |bytes| {
                pager.write(self.out, self.result_tty, bytes) catch |err| {
                    emit.logFmtSeverity(ctx, phase, .err, "error: cannot write the result ({s})", .{@errorName(err)});
                    exit_code = 1;
                };
            } else {
                payload.renderHuman(ctx, phase, data);
            }
        } else if (result.success) {
            if (result.segments) |segments| {
                emit.resultSegments(ctx, phase, segments);
            } else if (result.message) |msg| {
                emit.resultLine(ctx, phase, msg);
            }
        }
        if (!result.success) reportFailure(ctx, phase, args.command_path, &result);
        return exit_code;
    }

    /// A failure's error line and notes, on stderr. A failure that carries a
    /// payload, such as a verification report with issues, gets them too:
    /// the report is the result, and the error line says why the exit
    /// status is not 0.
    fn reportFailure(
        ctx: *mere.Context,
        phase: ?mere.ui.Phase,
        command_path: []const []const u8,
        result: *const types.CommandResult,
    ) void {
        if (result.segments) |segments| {
            emit.logSegmentsSeverity(ctx, phase, .err, segments);
        } else if (result.message orelse if (result.failure) |failure| failure.summary else null) |msg| {
            const error_segments = [_]mere.ui.Segment{
                .{ .text = "error", .kind = .err },
                .{ .text = ": ", .kind = .normal },
                .{ .text = msg, .kind = .normal },
            };
            emit.logSegmentsSeverity(ctx, phase, .err, &error_segments);
        } else {
            // Every failure gets exactly one error line, even from a
            // handler that reported nothing, so a non-zero exit is never
            // silent.
            var name_buf: [128]u8 = undefined;
            emit.logFmtSeverity(ctx, phase, .err, "error: {s} failed", .{joinCommandPath(&name_buf, command_path)});
        }
        for (result.notes) |note| {
            emit.logFmtSeverity(ctx, phase, .err, "  {s}", .{note});
        }
    }

    /// Write a command's outcome as the `--json` document. stderr gets what
    /// it gets without `--json`, except the result.
    fn finishJson(
        self: *CLI,
        ctx: *mere.Context,
        cmd: *const command.Command,
        phase: ?mere.ui.Phase,
        command_path: []const []const u8,
        result: *types.CommandResult,
    ) u8 {
        defer if (result.payload) |*data| data.deinit(ctx.allocator);

        if (result.success) {
            if (result.payload) |*data| {
                if (std.meta.activeTag(data.*) == cmd.meta.result.?) return self.writeJsonResult(ctx, phase, data);
            }
            // Never an empty document: a command that names a result and
            // returns none, or another, is a bug.
            const summary = "the command did not return the result it declares";
            emit.logFmtSeverity(ctx, phase, .err, "error: internal error: {s}", .{summary});
            return self.writeJsonFailure(ctx, phase, .{ .code = .internal, .summary = summary }, mere.errors.Code.internal.class().exitCode(), null);
        }

        // A failure that carries the command's declared result, such as a
        // verification that found issues, writes it beside the error. Any
        // other payload is not written.
        const report: ?*const payload.Payload = if (result.payload) |*data|
            (if (std.meta.activeTag(data.*) == cmd.meta.result.? and data.* != .surface) data else null)
        else
            null;
        reportFailure(ctx, phase, command_path, result);
        const failure = result.failure orelse types.Failure{
            .code = .failed,
            .summary = result.message orelse
                (if (result.segments) |segments| segmentText(ctx, segments) else null) orelse
                "the command failed",
        };
        return self.writeJsonFailure(ctx, phase, failure, result.exit_code, report);
    }

    /// Write `{"ok": true, "result": ...}` and return the exit status.
    fn writeJsonResult(self: *CLI, ctx: *mere.Context, phase: ?mere.ui.Phase, data: *const payload.Payload) u8 {
        var arena: std.heap.ArenaAllocator = .init(ctx.allocator);
        defer arena.deinit();
        var doc: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer doc.deinit();
        renderResultDocument(arena.allocator(), &doc.writer, self.json.command, data) catch |err| {
            // Nothing has reached stdout, and nothing will.
            self.json.written = true;
            emit.logFmtSeverity(ctx, phase, .err, "error: cannot write the result as JSON ({s})", .{@errorName(err)});
            return 1;
        };
        return self.writeJsonDocument(ctx, phase, doc.written(), 0);
    }

    /// Write `{"ok": false, "error": ...}`, with the command's `result` when
    /// the failure carries one, and return the exit status.
    fn writeJsonFailure(self: *CLI, ctx: *mere.Context, phase: ?mere.ui.Phase, failure: types.Failure, exit_code: u8, report: ?*const payload.Payload) u8 {
        var arena: std.heap.ArenaAllocator = .init(ctx.allocator);
        defer arena.deinit();
        var doc: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer doc.deinit();
        const view: payload.ErrorView = .{
            .code = failure.code,
            // A handler's own failure has no code, so its exit status says
            // what kind of failure it was.
            .class = std.enums.fromInt(mere.errors.ExitClass, exit_code) orelse failure.code.class(),
            .message = failure.summary,
            .subject = failure.subject,
            .detail = failure.detail,
            .frames = failure.frames,
            .hint = failure.hint,
        };
        renderFailureDocument(arena.allocator(), &doc.writer, self.json.command, exit_code, view, report) catch |err| {
            self.json.written = true;
            emit.logFmtSeverity(ctx, phase, .err, "error: cannot write the failure as JSON ({s})", .{@errorName(err)});
            return exit_code;
        };
        return self.writeJsonDocument(ctx, phase, doc.written(), exit_code);
    }

    fn writeJsonDocument(self: *CLI, ctx: *mere.Context, phase: ?mere.ui.Phase, bytes: []const u8, exit_code: u8) u8 {
        self.json.written = true;
        self.out.writeAll(bytes) catch |err| {
            emit.logFmtSeverity(ctx, phase, .err, "error: cannot write to stdout ({s})", .{@errorName(err)});
            return 1;
        };
        self.out.flush() catch |err| {
            emit.logFmtSeverity(ctx, phase, .err, "error: cannot write to stdout ({s})", .{@errorName(err)});
            return 1;
        };
        return exit_code;
    }

    fn renderResultDocument(arena: std.mem.Allocator, out: *std.Io.Writer, command_name: ?[]const u8, data: *const payload.Payload) !void {
        var jw: std.json.Stringify = .{ .writer = out };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(payload.json_schema_version);
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("command");
        try jw.write(command_name);
        try jw.objectField("result");
        if (data.* == .surface) {
            try describe.writeSurface(arena, &jw);
        } else {
            try payload.writeJson(arena, data, &jw);
        }
        try jw.endObject();
        try out.writeByte('\n');
    }

    fn renderFailureDocument(
        arena: std.mem.Allocator,
        out: *std.Io.Writer,
        command_name: ?[]const u8,
        exit_code: u8,
        view: payload.ErrorView,
        report: ?*const payload.Payload,
    ) !void {
        var jw: std.json.Stringify = .{ .writer = out };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(payload.json_schema_version);
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("command");
        try jw.write(command_name);
        try jw.objectField("exit");
        try jw.write(exit_code);
        try jw.objectField("error");
        try jw.write(view);
        if (report) |data| {
            try jw.objectField("result");
            try payload.writeJson(arena, data, &jw);
        }
        try jw.endObject();
        try out.writeByte('\n');
    }

    /// Refuse `--json` for what has no machine-readable result: exit 2, the
    /// error on stderr, and the document on stdout.
    fn refuseJson(self: *CLI, ctx: *mere.Context, phase: ?mere.ui.Phase, what: []const u8) u8 {
        var summary_buf: [192]u8 = undefined;
        const summary = std.mem.print(&summary_buf, "--json is not supported by {s}", .{what}) catch "--json is not supported here";
        const code: mere.errors.Code = .json_unsupported;
        var hint_buf: [128]u8 = undefined;
        const hint = code.hint(&hint_buf, "");
        emit.logFmtSeverity(ctx, phase, .err, "error: {s}", .{summary});
        if (hint) |text| emit.logFmtSeverity(ctx, phase, .err, "  fix: {s}", .{text});
        return self.writeJsonFailure(ctx, phase, .{ .code = code, .summary = summary, .hint = hint }, code.class().exitCode(), null);
    }

    /// The text of a handler's failure segments, in the diagnostic arena.
    fn segmentText(ctx: *mere.Context, segments: []const mere.ui.Segment) ?[]const u8 {
        var text: std.ArrayList(u8) = .empty;
        const arena = ctx.getDiagArena();
        for (segments) |segment| text.appendSlice(arena, segment.text) catch return null;
        return text.items;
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
        if (self.json.enabled) {
            const printed = std.mem.print(&self.json.usage_buf, fmt, fmt_args);
            ctx.ignore(printed, "keeping a usage error for the --json document, which then says only \"invalid input\"");
            if (printed) |text| self.json.usage = text else |_| {}
        }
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
                    self.suggestFlag(ctx, &suggestion_buf, long[2..], command_path)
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
            var suggestion_buf: [72]u8 = undefined;
            var suggestion: ?[]const u8 = null;
            if (std.mem.startsWith(u8, flag, "--")) {
                const name_end = std.mem.indexOfScalar(u8, flag, '=') orelse flag.len;
                suggestion = self.suggestFlag(ctx, &suggestion_buf, flag[2..name_end], &.{});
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
    fn suggestFlag(self: *CLI, ctx: *mere.Context, buf: []u8, name: []const u8, command_path: []const []const u8) ?[]const u8 {
        const closest = self.closestFlag(buf, name, command_path);
        ctx.ignore(closest, "suggesting an option for a mistyped one, which then has no suggestion");
        return if (closest) |found| found else |_| null;
    }

    fn closestFlag(self: *CLI, buf: []u8, name: []const u8, command_path: []const []const u8) !?[]const u8 {
        var names = std.ArrayList([]const u8).empty;
        defer names.deinit(self.allocator);
        if (self.registry.findCommand(command_path)) |cmd| {
            for (cmd.meta.flags) |flag| try names.append(self.allocator, flag.name);
        }
        for (self.global_flags) |flag| try names.append(self.allocator, flag.name);
        const closest = suggest.closest(name, names.items) orelse return null;
        return try std.mem.print(buf, "--{s}", .{closest});
    }

    fn typedFlag(buf: []u8, problem: parser.UsageProblem) []const u8 {
        if (problem.long) |long| return long;
        if (problem.short) |short| return std.mem.print(buf, "-{c}", .{short}) catch "-?";
        if (problem.flag) |flag| return std.mem.print(buf, "--{s}", .{flag}) catch flag;
        return "?";
    }

    /// Bare `mere`: the root, its profiles and repositories, and the commands
    /// to run next, read from disk without the store lock or the network. What
    /// cannot be read is shown as such, so it exits 0.
    fn showOrientation(self: *CLI, ctx: *mere.Context) u8 {
        const o = mere.orientation.collect(ctx, .{}) catch |err| {
            emitFormattedCliError(ctx, null, err, null);
            return command.exitCodeForError(err);
        };
        defer o.destroy();
        orientation_view.write(self.allocator, self.out, o, ctx.root_path, command.build_zon.version) catch |err| switch (err) {
            error.OutOfMemory => {
                emitFormattedCliError(ctx, null, MereError.OutOfMemory, null);
                return command.exitCodeForError(MereError.OutOfMemory);
            },
            error.WriteFailed => return writeFailed(ctx),
        };
        self.out.flush() catch return writeFailed(ctx);
        return 0;
    }

    /// What happened to the output, for `finalExitCode`.
    pub const Output = struct {
        /// Whether a write to stdout failed.
        write_failed: bool,
        /// Whether part of the human-readable result could not be made.
        result_lost: bool,
        /// Under --json that result is discarded, so losing it is no failure.
        json: bool,
    };

    /// The exit status of a command that ended with `exit_code`. One that
    /// succeeded still fails when its output did not get out whole.
    pub fn finalExitCode(ctx: *mere.Context, exit_code: u8, output: Output) u8 {
        if (exit_code != 0) return exit_code;
        if (output.write_failed) return writeFailed(ctx);
        if (output.result_lost and !output.json) return resultIncomplete(ctx);
        return 0;
    }

    /// Report output that could not be written, and return the exit status.
    pub fn writeFailed(ctx: *mere.Context) u8 {
        emit.logFmtSeverity(ctx, null, .err, "error: cannot write to stdout", .{});
        return 1;
    }

    /// Report a result that is missing a part, and return the exit status.
    fn resultIncomplete(ctx: *mere.Context) u8 {
        emit.logLineSeverity(ctx, null, .err, "error: the output is incomplete: out of memory");
        return 1;
    }

    /// Show help for the root command
    fn showRootHelp(self: *CLI) !void {
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(path.currentIo(), &stdout_buffer);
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
            &.{},
        );
        defer self.allocator.free(help_text);

        try stdout.writeAll(help_text);
        try stdout.print("Use '{s} help <topic>' for a guide to {s}.\n", .{ self.program_name, topics.name_list });
        try stdout.flush();
    }

    /// Show help for a specific command
    fn showCommandHelp(self: *CLI, cmd: *const command.Command, command_path: []const []const u8) !void {
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(path.currentIo(), &stdout_buffer);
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
            cmd.meta.examples,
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
    fn handleVersionRequest(self: *CLI, ctx: *mere.Context) u8 {
        var stdout_buffer: [1024]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writerStreaming(path.currentIo(), &stdout_buffer);
        const stdout = self.help_out orelse &stdout_writer.interface;
        stdout.print("mere {s}\n", .{command.build_zon.version}) catch return writeFailed(ctx);
        stdout.flush() catch return writeFailed(ctx);
        return 0;
    }

    /// Handle help requests by determining the correct context
    fn handleHelpRequest(self: *CLI, ctx: *mere.Context, args: []const []const u8) u8 {
        var command_path = self.inferHelpCommandPath(args) catch return self.showHelpFor(ctx, &.{});
        defer command_path.deinit(self.allocator);
        return self.showHelpFor(ctx, command_path.items);
    }

    /// Show the help of the command `command_path` names, or the root help
    /// when it names none. Help that was asked for exits 0, unless it could
    /// not be shown.
    fn showHelpFor(self: *CLI, ctx: *mere.Context, command_path: []const []const u8) u8 {
        const cmd = if (command_path.len == 0) null else self.registry.findCommand(command_path);
        const shown = if (cmd) |found| self.showCommandHelp(found, command_path) else self.showRootHelp();
        shown catch |err| return helpFailed(ctx, err);
        return 0;
    }

    /// Report help that could not be shown, and return the exit status.
    fn helpFailed(ctx: *mere.Context, err: error{ OutOfMemory, WriteFailed }) u8 {
        switch (err) {
            error.OutOfMemory => {
                emitFormattedCliError(ctx, null, MereError.OutOfMemory, null);
                return command.exitCodeForError(MereError.OutOfMemory);
            },
            error.WriteFailed => return writeFailed(ctx),
        }
    }

    /// The top-level command or help topic closest to `name`, if one is close.
    fn closestHelpName(self: *CLI, name: []const u8) !?[]const u8 {
        var names = try self.visibleSubcommandNames(null, true);
        defer names.deinit(self.allocator);
        try names.appendSlice(self.allocator, &topics.names);
        return suggest.closest(name, names.items);
    }

    /// What `help` asks for when it stands where a command would.
    const HelpWord = union(enum) {
        /// Nothing follows it: the list of commands.
        alone,
        /// A command follows it: that command's help. The path is owned.
        command: CommandPath,
        /// A topic follows it, for the `help` command to show.
        topic,
        /// Neither a topic nor a command follows it.
        unknown: []const u8,
    };

    /// Whether `args` is `help` in place of a command, and what it names.
    /// Null for any other invocation, including `help` after a command,
    /// which asks for that command's help as `--help` does.
    fn helpWord(self: *CLI, args: []const []const u8) ?HelpWord {
        var prescan = prescanGlobalFlags(self.allocator, args[1..], self.global_flags) catch return null;
        defer prescan.deinit(self.allocator);
        const words = prescan.filtered_args;
        if (words.len == 0 or !std.mem.eql(u8, words[0], "help")) return null;
        const rest = words[1..];
        // `--version` means the version wherever it is.
        if (self.isVersionRequest(args)) return null;
        if (rest.len == 0) return .alone;

        // `mere help <anything> --help` asks about `help` itself.
        for (rest) |word| {
            if (std.mem.eql(u8, word, "--")) break;
            if (std.mem.eql(u8, word, "--help") or std.mem.eql(u8, word, "-h")) {
                const own = self.allocator.dupe([]const u8, words[0..1]) catch return null;
                return .{ .command = .{ .items = own } };
            }
        }
        if (topics.find(rest[0]) != null) return .topic;
        if (self.registry.findCommand(rest[0..1]) == null) {
            // An option such as `-p` is the handler's to refuse; `--`
            // names nothing.
            if (std.mem.startsWith(u8, rest[0], "-") and !std.mem.eql(u8, rest[0], "--")) return .topic;
            return .{ .unknown = rest[0] };
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        argv.append(self.allocator, args[0]) catch return null;
        argv.appendSlice(self.allocator, rest) catch return null;
        const command_path = self.inferCommandPath(argv.items) catch return null;
        return .{ .command = command_path };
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
                if (findGlobalFlag(global_flags, arg)) |flag| {
                    // The next argument is this flag's value, not a command.
                    if (flag.flag_type != .bool) i += 1;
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

    /// `words` joined with spaces in `buf`, or null if they do not fit.
    fn joinWords(buf: []u8, words: []const []const u8) ?[]const u8 {
        var writer = std.Io.Writer.fixed(buf);
        for (words, 0..) |word, i| {
            if (i > 0) writer.writeByte(' ') catch return null;
            writer.writeAll(word) catch return null;
        }
        return writer.buffered();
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
