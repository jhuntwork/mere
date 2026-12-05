const std = @import("std");
const mere = @import("mere");
const types = @import("../types.zig");
const command = @import("../command.zig");
const MereError = mere.errors.MereError;

// Import init module
const init_mod = @import("mere").init;

/// Init command metadata
const init_meta = command.CommandMeta{
    .name = "init",
    .description = "Initialize Mere filesystem layout and authenticated official repository defaults",
    .flags = &[_]types.Flag{
        .{
            .name = "dry-run",
            .short = 'n',
            .description = "Show what would be done without doing it",
            .flag_type = .bool,
        },
        .{
            .name = "no-defaults",
            .description = "Initialize directories only; skip official repository configuration and key downloads",
            .flag_type = .bool,
        },
    },
};

fn writeSetupAction(out: *std.Io.Writer, action: init_mod.SetupAction, name: []const u8, path: ?[]const u8) MereError!void {
    switch (action) {
        .skipped => {},
        .preserved => if (path) |value|
            out.print("Preserved existing {s}: {s}\n", .{ name, value }) catch return MereError.OutOfMemory
        else
            out.print("Preserved existing {s}\n", .{name}) catch return MereError.OutOfMemory,
        .already_present => if (path) |value|
            out.print("{s} already present: {s}\n", .{ name, value }) catch return MereError.OutOfMemory
        else
            out.print("{s} already present in the selected root\n", .{name}) catch return MereError.OutOfMemory,
        .would_install => {
            const value = path orelse unreachable;
            out.print("Would download and install {s}: {s}\n", .{ name, value }) catch return MereError.OutOfMemory;
        },
        .installed => {
            const value = path orelse unreachable;
            out.print("Installed {s}: {s}\n", .{ name, value }) catch return MereError.OutOfMemory;
        },
    }
}

/// Init command handler
pub fn handleInit(ctx: *mere.Context, args: *const types.ParsedArgs) MereError!types.CommandResult {
    const dry_run = args.getBool("dry-run");
    const verbose = args.getBool("verbose");

    const options = init_mod.InitOptions{
        .dry_run = dry_run,
        .verbose = verbose,
        .no_defaults = args.getBool("no-defaults"),
    };

    // Run initialization
    var result = init_mod.initialize(ctx, options) catch |err| {
        const msg = switch (err) {
            init_mod.InitError.PermissionDenied => "filesystem permission denied; use a writable root or appropriate privileges",
            init_mod.InitError.FileSystem => "filesystem operation failed",
            init_mod.InitError.InvalidInput => "invalid filesystem state detected",
            init_mod.InitError.InvalidConfig, init_mod.InitError.ParseError => "existing Mere configuration is invalid and was preserved; use --no-defaults to repair directories without repository bootstrap",
            init_mod.InitError.ReadError => "could not read existing Mere configuration; check its permissions or use --no-defaults",
            init_mod.InitError.InvalidOfficialConfig => "official repository configuration did not match this release's approved trust policy",
            init_mod.InitError.InvalidOfficialKey => "downloaded official public key has an invalid Mere key-file format",
            init_mod.InitError.StagingUnavailable => "official bootstrap needs safe writable /tmp storage; use --no-defaults for an offline or custom root",
            init_mod.InitError.UntrustedOfficialKey => "official repository key did not match this release's approved fingerprint",
            init_mod.InitError.KeyConflict => "an existing key conflicts with the official key and was preserved",
            init_mod.InitError.InvalidBootstrapDestination => "an existing bootstrap path is not a regular file and was preserved; use --no-defaults for custom setup",
            init_mod.InitError.BootstrapStateChanged => "setup changed during initialization; rerun mere store init to re-check it",
            init_mod.InitError.PublishedNotDurable => "a setup file is visible but may not survive power loss; rerun mere store init to repair durability",
            init_mod.InitError.Network, init_mod.InitError.ConnectionTimeout => "failed to download official repository setup",
            init_mod.InitError.DownloadTooLarge => "official repository response exceeded its documented size limit",
            init_mod.InitError.OutOfMemory => "out of memory",
            else => "initialization failed",
        };
        return try command.errorResult(ctx, err, msg);
    };
    defer result.deinit();

    // Build output
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(ctx.allocator);
    var out_buf: std.Io.Writer.Allocating = .fromArrayList(ctx.allocator, &output);
    const out = &out_buf.writer;

    // Show what will be done or was done
    if (result.issues_found == 0 and result.changes_applied == 0) {
        out.writeAll("All directories are correctly configured") catch return MereError.OutOfMemory;
    } else {
        // Always show the summary of changes
        for (result.checks.items) |check| {
            switch (check.status) {
                .ok => {},
                .missing => {
                    if (dry_run) {
                        out.print("Would create {s} (mode {o:0>4})\n", .{ check.path, check.expected_mode }) catch return MereError.OutOfMemory;
                    } else {
                        out.print("Created {s} (mode {o:0>4})\n", .{ check.path, check.expected_mode }) catch return MereError.OutOfMemory;
                    }
                },
                .wrong_permissions => {
                    if (dry_run) {
                        out.print("Would fix permissions on {s} ({o:0>4} -> {o:0>4})\n", .{
                            check.path,
                            check.actual_mode.?,
                            check.expected_mode,
                        }) catch return MereError.OutOfMemory;
                    } else {
                        out.print("Fixed permissions on {s} ({o:0>4} -> {o:0>4})\n", .{
                            check.path,
                            check.actual_mode.?,
                            check.expected_mode,
                        }) catch return MereError.OutOfMemory;
                    }
                },
                .wrong_ownership => {
                    if (dry_run) {
                        out.print("Would fix ownership on {s} ({s} -> {s})\n", .{
                            check.path,
                            check.actual_owner.?,
                            check.expected_owner,
                        }) catch return MereError.OutOfMemory;
                    } else {
                        out.print("Fixed ownership on {s} ({s} -> {s})\n", .{
                            check.path,
                            check.actual_owner.?,
                            check.expected_owner,
                        }) catch return MereError.OutOfMemory;
                    }
                },
                .not_directory => out.print("Error: {s} exists but is not a directory\n", .{check.path}) catch return MereError.OutOfMemory,
            }
        }

        // Summary
        if (dry_run) {
            out.print("\n{d} change(s) would be applied", .{result.issues_found}) catch return MereError.OutOfMemory;
        } else {
            out.print("\n{d} change(s) applied", .{result.changes_applied}) catch return MereError.OutOfMemory;
        }
    }

    const config_path = std.fs.path.join(ctx.allocator, &.{ ctx.root_path, "mere", "config.kdl" }) catch return MereError.OutOfMemory;
    defer ctx.allocator.free(config_path);
    const key_path = result.key_path;
    out.writeAll("\n") catch return MereError.OutOfMemory;
    if (options.no_defaults) {
        out.writeAll("Skipped official repository defaults (--no-defaults)\n") catch return MereError.OutOfMemory;
    } else {
        try writeSetupAction(out, result.config_action, "official repository configuration", config_path);
        try writeSetupAction(out, result.key_action, "official repository key", key_path);
    }
    output = out_buf.toArrayList();

    // Always succeed if we got here - any errors during fixes would have returned early
    const success = true;
    const exit_code: u8 = 0;

    return types.CommandResult{
        .success = success,
        .exit_code = exit_code,
        .message = try ctx.allocator.dupe(u8, output.items),
    };
}

/// Create the init command
pub fn createCommand(allocator: std.mem.Allocator) !*command.Command {
    const init_cmd = try allocator.create(command.Command);
    init_cmd.* = command.Command.init(allocator, init_meta, handleInit);

    return init_cmd;
}
