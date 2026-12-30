const std = @import("std");

/// A 64-bit ELF program header with raw integer fields. Zig 0.17's
/// `std.elf.Elf64.Phdr` types the segment kind as an enum, and these headers
/// are read from untrusted files, where any segment type value can appear.
const Elf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};
const pt_interp: u32 = @backingInt(std.elf.PT.INTERP);
const pt_load: u32 = @backingInt(std.elf.PT.LOAD);
const pt_dynamic: u32 = @backingInt(std.elf.PT.DYNAMIC);

comptime {
    std.debug.assert(@sizeOf(Elf64Phdr) == 56);
}
const Context = @import("mere.zig").Context;
const pkg = @import("package.zig");
const Dependency = pkg.Dependency;
const Provision = pkg.Provision;
const errors = @import("errors.zig");
const path_mod = @import("path.zig");
const native_endian = @import("builtin").target.cpu.arch.endian();

/// ELF operations error set
///
/// Standard Errors:
/// - OutOfMemory: Memory allocation failed during ELF operations
/// - FileSystem: File operations failed (reading ELF files, seeking, etc.)
/// - InvalidInput: Invalid ELF file or malformed input data
/// - CorruptData: ELF file structure is corrupted or invalid
///
/// ELF-Specific Errors:
/// - DynstrSectionNotFound: Dynamic string table section not found in ELF file
/// - SectionHeaderOverflow: Section or string-table offset exceeds file size
const Std = errors.StandardErrors;
pub const ElfError = Std.OutOfMemory || Std.FileSystem || Std.InvalidInput || Std.CorruptData || error{
    DynstrSectionNotFound,
    SectionHeaderOverflow,
};

pub const ElfScanResult = struct {
    deps: std.array_list.Managed(Dependency),
    provisions: std.array_list.Managed(Provision),
};

pub const ElfClass = enum {
    elf32,
    elf64,
};

pub const ElfHeaderInfo = struct {
    class: ElfClass,
    endian: std.lang.Endian,
    elf_type: u16,
    machine: u16,
};

pub const RuntimeMetadataScanDisposition = enum {
    scan,
    skip_non_runtime_type,
    skip_foreign_target,
    skip_unknown_target,
    skip_unsupported_layout,
};

const TargetElfInfo = struct {
    class: ElfClass,
    endian: std.lang.Endian,
    machine: u16,
};

/// Return `err`, explained as a failure of `step` on the file at `path`.
fn stepFailure(ctx: *Context, err: anytype, path: []const u8, comptime step: []const u8) @TypeOf(err) {
    return ctx.failFmt(err, path, "failed to " ++ step ++ ": {s}", .{@errorName(err)});
}

/// Read one of the file's fixed-size tables. The caller has checked that it
/// lies inside the file.
fn readStruct(ctx: *Context, comptime T: type, file: *const std.Io.File, path: []const u8, offset: u64, comptime what: []const u8) !T {
    var value: T = undefined;
    const bytes = std.mem.asBytes(&value);
    const len = file.readPositionalAll(path_mod.currentIo(), bytes, offset) catch |err|
        return stepFailure(ctx, err, path, "read " ++ what);
    if (len < bytes.len) return ctx.fail(ElfError.CorruptData, path, "the file ends inside " ++ what);
    return value;
}

pub fn readElfHeaderInfo(ctx: *Context, file_path: []const u8) !ElfHeaderInfo {
    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(file_path) catch |err| return stepFailure(ctx, err, file_path, "open ELF file");
    defer file.close(io);

    var header_bytes: [20]u8 = undefined;
    const bytes_read = file.readPositionalAll(io, &header_bytes, 0) catch |err| return stepFailure(ctx, err, file_path, "read ELF header");
    if (bytes_read < header_bytes.len) return ctx.fail(ElfError.InvalidInput, file_path, "file too small to be a valid ELF");
    if (!std.mem.eql(u8, header_bytes[0..4], "\x7fELF")) return ctx.fail(ElfError.InvalidInput, file_path, "invalid ELF magic");

    const elf_class = switch (header_bytes[std.elf.EI_CLASS]) {
        std.elf.ELFCLASS32 => ElfClass.elf32,
        std.elf.ELFCLASS64 => ElfClass.elf64,
        else => |class| return ctx.failFmt(ElfError.InvalidInput, file_path, "unknown ELF class {d}", .{class}),
    };
    const endian: std.lang.Endian = switch (header_bytes[std.elf.EI_DATA]) {
        std.elf.ELFDATA2LSB => .little,
        std.elf.ELFDATA2MSB => .big,
        else => |encoding| return ctx.failFmt(ElfError.InvalidInput, file_path, "unknown ELF byte order {d}", .{encoding}),
    };
    const e_type_bytes: [2]u8 = .{ header_bytes[16], header_bytes[17] };
    const e_machine_bytes: [2]u8 = .{ header_bytes[18], header_bytes[19] };

    return .{
        .class = elf_class,
        .endian = endian,
        .elf_type = std.mem.readInt(u16, &e_type_bytes, endian),
        .machine = std.mem.readInt(u16, &e_machine_bytes, endian),
    };
}

pub fn runtimeMetadataScanDisposition(target_arch: []const u8, header: ElfHeaderInfo) RuntimeMetadataScanDisposition {
    const et_exec = @backingInt(std.elf.ET.EXEC);
    const et_dyn = @backingInt(std.elf.ET.DYN);
    if (header.elf_type != et_exec and header.elf_type != et_dyn) return .skip_non_runtime_type;

    const target = targetElfInfoForArch(target_arch) orelse return .skip_unknown_target;
    if (header.class != target.class or header.endian != target.endian or header.machine != target.machine) {
        return .skip_foreign_target;
    }

    if (header.class != .elf64 or header.endian != native_endian) return .skip_unsupported_layout;
    return .scan;
}

fn targetElfInfoForArch(arch: []const u8) ?TargetElfInfo {
    if (std.mem.eql(u8, arch, "any")) return null;
    if (std.mem.eql(u8, arch, "x86_64")) {
        return .{
            .class = .elf64,
            .endian = .little,
            .machine = @backingInt(std.elf.EM.X86_64),
        };
    }
    if (std.mem.eql(u8, arch, "aarch64")) {
        return .{
            .class = .elf64,
            .endian = .little,
            .machine = @backingInt(std.elf.EM.AARCH64),
        };
    }
    return null;
}

/// Read ELF object type (`e_type`) from file header.
/// Returns null for non-ELF files and unsupported endianness. A file that
/// cannot be read is an error: it may still be an ELF file.
pub fn readElfType(file_path: []const u8) !?std.elf.ET {
    const io = path_mod.currentIo();
    var file = try path_mod.openExistingFile(file_path);
    defer file.close(io);

    var ident: [16]u8 = undefined;
    const ident_read = try file.readPositionalAll(io, &ident, 0);
    if (ident_read < 16) return null;
    if (!std.mem.eql(u8, ident[0..4], "\x7fELF")) return null;

    const ei_data = ident[std.elf.EI_DATA];
    const endian: std.lang.Endian = switch (ei_data) {
        std.elf.ELFDATA2LSB => .little,
        std.elf.ELFDATA2MSB => .big,
        else => return null,
    };

    var e_type_bytes: [2]u8 = undefined;
    const e_type_read = try file.readPositionalAll(io, &e_type_bytes, 16);
    if (e_type_read < 2) return null;
    return @fromBackingInt(@intCast(std.mem.readInt(u16, &e_type_bytes, endian)));
}

/// Scan an ELF file for dependencies, SONAME provisions, and interpreter metadata.
pub fn scanElfMetadata(ctx: *Context, path: []const u8) !ElfScanResult {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    var file = path_mod.openExistingFile(path) catch |err| {
        return stepFailure(ctx, err, path, "open ELF file");
    };
    defer file.close(io);

    const file_size = (file.stat(io) catch |err| {
        return stepFailure(ctx, err, path, "read ELF file size");
    }).size;
    if (file_size < @sizeOf(std.elf.Elf64_Ehdr)) {
        ctx.debug("file too small to be a valid elf file: {d} bytes", .{file_size});
        return ctx.fail(ElfError.InvalidInput, path, "file too small to be a valid ELF");
    }

    const elf_header = try readStruct(ctx, std.elf.Elf64_Ehdr, &file, path, 0, "the ELF header");

    if (!std.mem.eql(u8, elf_header.e_ident[0..4], "\x7fELF")) {
        ctx.debug("not a valid elf file (invalid magic number)", .{});
        return ctx.fail(ElfError.InvalidInput, path, "invalid ELF magic");
    }

    const shoff = elf_header.e_shoff;
    const shentsize = elf_header.e_shentsize;
    const shnum = elf_header.e_shnum;
    const shstrndx = elf_header.e_shstrndx;

    var dynamic_section_offset: u64 = 0;
    var dynamic_section_size: u64 = 0;
    var dynstr_section_offset: u64 = 0;
    var dynstr_section_size: u64 = 0;

    if (shnum > 0 and shentsize > 0 and shoff +| @sizeOf(std.elf.Elf64_Shdr) > file_size) {
        return ctx.fail(ElfError.SectionHeaderOverflow, path, "section header offset exceeds file size");
    }
    if (shnum > 0 and shentsize > 0 and shstrndx < shnum) {
        // Saturating, so an offset too large to add to is out of bounds too.
        const shstr_offset = shoff +| @as(u64, shstrndx) * shentsize;
        if (shstr_offset +| @sizeOf(std.elf.Elf64_Shdr) > file_size) {
            ctx.debug("string table header offset exceeds file size", .{});
            return ctx.fail(ElfError.SectionHeaderOverflow, path, "section header offset exceeds file size");
        }

        const shstr_header = try readStruct(ctx, std.elf.Elf64_Shdr, &file, path, shstr_offset, "the section header table");

        // `shoff` is now known to lie inside the file, so these cannot overflow.
        var i: u64 = 0;
        while (i < shnum) : (i += 1) {
            const total_offset = shoff + i * shentsize;
            if (total_offset + @sizeOf(std.elf.Elf64_Shdr) > file_size) break;

            const section_header = try readStruct(ctx, std.elf.Elf64_Shdr, &file, path, total_offset, "the section header table");

            const section_name = readSectionName(allocator, &file, file_size, shstr_header.sh_offset, section_header.sh_name) catch |err| switch (err) {
                ElfError.SectionHeaderOverflow, ElfError.CorruptData => continue,
                else => return stepFailure(ctx, err, path, "read section name"),
            };
            defer allocator.free(section_name);
            if (std.mem.eql(u8, section_name, ".dynamic")) {
                ctx.debug(".dynamic section at offset {d} size {d}", .{ section_header.sh_offset, section_header.sh_size });
                dynamic_section_offset = section_header.sh_offset;
                dynamic_section_size = section_header.sh_size;
            } else if (std.mem.eql(u8, section_name, ".dynstr")) {
                ctx.debug(".dynstr section at offset {d} size {d}", .{ section_header.sh_offset, section_header.sh_size });
                dynstr_section_offset = section_header.sh_offset;
                dynstr_section_size = section_header.sh_size;
            }
        }
    }

    if (dynamic_section_offset == 0) {
        // Section headers are optional at run time and tools such as sstrip
        // remove them, so find the tables the way the loader does.
        try resolveDynamicTableFromProgramHeaders(ctx, path, &file, file_size, elf_header, &dynamic_section_offset, &dynamic_section_size, &dynstr_section_offset, &dynstr_section_size);
        if (dynamic_section_offset == 0 or dynstr_section_offset == 0) {
            ctx.debug("no usable dynamic table in elf file", .{});
            return interpreterOnlyResult(ctx, path, &file, file_size, elf_header);
        }
    } else if (dynstr_section_offset == 0) {
        return ctx.fail(ElfError.DynstrSectionNotFound, path, "missing .dynstr section");
    }

    const dynamic_section = loadElfStringTable(&file, allocator, dynamic_section_offset, dynamic_section_size, file_size) catch |err| {
        return stepFailure(ctx, err, path, "read .dynamic section");
    };
    defer allocator.free(dynamic_section);

    const dynstr = loadElfStringTable(&file, allocator, dynstr_section_offset, dynstr_section_size, file_size) catch |err| {
        return stepFailure(ctx, err, path, "read .dynstr section");
    };
    defer allocator.free(dynstr);

    var deps = std.array_list.Managed(Dependency).init(ctx.allocator);
    errdefer {
        for (deps.items) |item| {
            var owned = item;
            owned.deinit(allocator);
        }
        deps.deinit();
    }

    var provisions = std.array_list.Managed(Provision).init(ctx.allocator);
    errdefer {
        for (provisions.items) |item| {
            var owned = item;
            owned.deinit(allocator);
        }
        provisions.deinit();
    }

    var saw_soname = false;
    var entry_offset: usize = 0;
    while (entry_offset + @sizeOf(std.elf.Elf64_Dyn) <= dynamic_section.len) : (entry_offset += @sizeOf(std.elf.Elf64_Dyn)) {
        // Read fields by offset rather than pointer-casting: dynamic_section is a
        // byte buffer from allocator.alloc (1-byte aligned), so @alignCast to
        // *Elf64_Dyn panics in safe builds when the buffer base isn't 8-byte
        // aligned. The .dynamic entry is { d_tag: i64, d_val/d_ptr: u64 }.
        // Endianness matches native_endian (guaranteed by the scan's earlier guard).
        const d_tag = std.mem.readInt(i64, dynamic_section[entry_offset..][0..8], native_endian);
        const d_val = std.mem.readInt(u64, dynamic_section[entry_offset + 8 ..][0..8], native_endian);
        if (d_tag == std.elf.DT_NEEDED or d_tag == std.elf.DT_SONAME) {
            const str_offset = @as(usize, @intCast(d_val));
            if (str_offset >= dynstr.len) continue;

            var end = str_offset;
            while (end < dynstr.len and dynstr[end] != 0) : (end += 1) {}
            if (end > str_offset) {
                const str = dynstr[str_offset..end];
                const resource = try allocator.dupe(u8, str);
                if (d_tag == std.elf.DT_NEEDED) {
                    ctx.debug("dependency: {s} (type: {s})", .{ resource, pkg.DependencyType.elf_needed.toString() });
                    errdefer allocator.free(resource);
                    try deps.append(.{ .resource = resource, .dep_type = .elf_needed });
                } else {
                    saw_soname = true;
                    ctx.debug("soname: {s} (type: {s})", .{ resource, pkg.ProvisionType.elf_soname.toString() });
                    errdefer allocator.free(resource);
                    try provisions.append(.{ .resource = resource, .prov_type = .elf_soname });
                }
            }
        }
    }

    ctx.debug("{d} dependencies and {d} sonames before processing interpreter", .{ deps.items.len, provisions.items.len });

    // Special case: if this is libc.so, ensure it provides libc.so
    // This handles musl libc which doesn't have a DT_SONAME entry
    const basename = std.fs.path.basename(path);
    if (std.mem.eql(u8, basename, "libc.so")) {
        ctx.debug("creating libc.so provision for musl libc", .{});
        const resource = try ctx.allocator.dupe(u8, "libc.so");
        errdefer ctx.allocator.free(resource);
        try provisions.append(.{ .resource = resource, .prov_type = .elf_soname });
    }

    // Fallback for shared objects without DT_SONAME (e.g. libperl.so):
    // provide the library filename so DT_NEEDED entries can resolve.
    if (!saw_soname and isSharedObjectBasename(basename)) {
        ctx.debug("no soname found, using basename fallback provision: {s}", .{basename});
        const resource = try ctx.allocator.dupe(u8, basename);
        errdefer ctx.allocator.free(resource);
        try provisions.append(.{ .resource = resource, .prov_type = .elf_soname });
    }

    try appendInterpreterDependency(ctx, path, &file, file_size, elf_header, &deps);

    return .{ .deps = deps, .provisions = provisions };
}

/// Appends the PT_INTERP program header as an interpreter dependency.
///
/// A binary can name an interpreter and still carry no `.dynamic` section
/// (a custom or static-PIE style layout), so the interpreter scan cannot
/// live behind the `.dynamic` lookup.
fn appendInterpreterDependency(
    ctx: *Context,
    path: []const u8,
    file: *std.Io.File,
    file_size: u64,
    elf_header: std.elf.Elf64_Ehdr,
    deps: *std.array_list.Managed(Dependency),
) !void {
    const allocator = ctx.allocator;
    const io = path_mod.currentIo();
    const phoff = elf_header.e_phoff;
    const phentsize = elf_header.e_phentsize;
    const phnum = elf_header.e_phnum;

    // Bound the table by the file size before multiplying, so that neither
    // `i * phentsize` nor `phoff + entry` can overflow, and a header that runs
    // past the end of the file is skipped instead of panicking in a safe build.
    const header_size: u64 = @sizeOf(Elf64Phdr);
    if (phentsize == 0 or phoff > file_size) return;
    const span = file_size - phoff;
    if (span < header_size) return;
    const last_entry = (span - header_size) / phentsize;
    const limit = @min(@as(u64, phnum), last_entry + 1);

    var i: u64 = 0;
    while (i < limit) : (i += 1) {
        const total_ph_offset = phoff + i * phentsize;

        const phdr = try readStruct(ctx, Elf64Phdr, file, path, total_ph_offset, "the program header table");

        if (phdr.p_type == pt_interp) {
            ctx.debug("pt_interp section at offset {d} size {d}", .{ phdr.p_offset, phdr.p_filesz });

            if (phdr.p_filesz > 0 and phdr.p_filesz < 256) { // Reasonable size limit
                var interp_buf: [256]u8 = undefined;
                const bytes_read = file.readPositionalAll(io, interp_buf[0..@intCast(phdr.p_filesz)], phdr.p_offset) catch |err| {
                    return stepFailure(ctx, err, path, "read ELF interpreter");
                };

                var end: usize = 0;
                while (end < bytes_read and interp_buf[end] != 0) : (end += 1) {}

                if (end > 0) {
                    const resource = try allocator.dupe(u8, interp_buf[0..end]);
                    ctx.debug("interpreter: {s} (type: {s})", .{ resource, pkg.DependencyType.elf_interpreter.toString() });
                    errdefer allocator.free(resource);
                    try deps.append(.{ .resource = resource, .dep_type = .elf_interpreter });
                }
            }
            return;
        }
    }
}

/// A scan result that carries only the PT_INTERP dependency.
///
/// A file with no usable dynamic table (a static binary, or one with neither
/// section headers nor PT_DYNAMIC) still names its interpreter, and that name
/// must survive.
fn interpreterOnlyResult(
    ctx: *Context,
    path: []const u8,
    file: *std.Io.File,
    file_size: u64,
    elf_header: std.elf.Elf64_Ehdr,
) !ElfScanResult {
    var deps = std.array_list.Managed(Dependency).init(ctx.allocator);
    errdefer {
        for (deps.items) |item| {
            var owned = item;
            owned.deinit(ctx.allocator);
        }
        deps.deinit();
    }
    try appendInterpreterDependency(ctx, path, file, file_size, elf_header, &deps);
    return .{
        .deps = deps,
        .provisions = std.array_list.Managed(Provision).init(ctx.allocator),
    };
}

const ElfLoadSegment = struct {
    vaddr: u64,
    offset: u64,
    filesz: u64,
};

/// Finds the `.dynamic` and `.dynstr` file ranges through the program headers.
///
/// Section headers are optional at run time, so a binary stripped of them keeps
/// PT_DYNAMIC but loses the `.dynamic` section the section-header scan needs.
/// The loader reads `DT_STRTAB` as a virtual address and maps it through the
/// PT_LOAD segment that contains it; this does the same.
///
/// Both output offsets stay zero when the file has no usable PT_DYNAMIC,
/// DT_STRTAB or DT_STRSZ, so the caller can fall back to the interpreter alone.
fn resolveDynamicTableFromProgramHeaders(
    ctx: *Context,
    path: []const u8,
    file: *std.Io.File,
    file_size: u64,
    elf_header: std.elf.Elf64_Ehdr,
    dynamic_offset: *u64,
    dynamic_size: *u64,
    dynstr_offset: *u64,
    dynstr_size: *u64,
) !void {
    const allocator = ctx.allocator;
    const phoff = elf_header.e_phoff;
    const phentsize = elf_header.e_phentsize;
    const phnum = elf_header.e_phnum;

    // Bound the table by the file size before multiplying, as the interpreter
    // scan does, so no offset can overflow.
    const header_size: u64 = @sizeOf(Elf64Phdr);
    if (phentsize == 0 or phoff > file_size) return;
    const span = file_size - phoff;
    if (span < header_size) return;
    const last_entry = (span - header_size) / phentsize;
    const limit = @min(@as(u64, phnum), last_entry + 1);

    var dynamic_phdr: ?Elf64Phdr = null;
    var loads: [32]ElfLoadSegment = undefined;
    var load_count: usize = 0;

    var i: u64 = 0;
    while (i < limit) : (i += 1) {
        const total_ph_offset = phoff + i * phentsize;

        const phdr = try readStruct(ctx, Elf64Phdr, file, path, total_ph_offset, "the program header table");

        if (phdr.p_type == pt_dynamic) {
            dynamic_phdr = phdr;
        } else if (phdr.p_type == pt_load and load_count < loads.len) {
            loads[load_count] = .{
                .vaddr = phdr.p_vaddr,
                .offset = phdr.p_offset,
                .filesz = phdr.p_filesz,
            };
            load_count += 1;
        }
    }

    const dyn_phdr = dynamic_phdr orelse return;
    if (dyn_phdr.p_filesz == 0) return;
    if (dyn_phdr.p_filesz % @sizeOf(std.elf.Elf64_Dyn) != 0) return;

    const dyn_entries = loadElfStringTable(file, allocator, dyn_phdr.p_offset, dyn_phdr.p_filesz, file_size) catch |err| {
        return stepFailure(ctx, err, path, "read PT_DYNAMIC segment");
    };
    defer allocator.free(dyn_entries);

    var strtab: u64 = 0;
    var strsz: u64 = 0;
    var entry_offset: usize = 0;
    while (entry_offset + @sizeOf(std.elf.Elf64_Dyn) <= dyn_entries.len) : (entry_offset += @sizeOf(std.elf.Elf64_Dyn)) {
        const d_tag = std.mem.readInt(i64, dyn_entries[entry_offset..][0..8], native_endian);
        const d_val = std.mem.readInt(u64, dyn_entries[entry_offset + 8 ..][0..8], native_endian);
        if (d_tag == std.elf.DT_STRTAB) {
            strtab = d_val;
        } else if (d_tag == std.elf.DT_STRSZ) {
            strsz = d_val;
        }
    }
    if (strtab == 0 or strsz == 0) return;

    for (loads[0..load_count]) |segment| {
        if (strtab < segment.vaddr) continue;
        const delta = strtab - segment.vaddr;
        if (delta >= segment.filesz) continue;
        // The string table must sit inside the segment's file range, and the
        // file offset must not overflow.
        if (strsz > segment.filesz - delta) return;
        if (delta > std.math.maxInt(u64) - segment.offset) return;
        dynstr_offset.* = segment.offset + delta;
        dynstr_size.* = strsz;
        dynamic_offset.* = dyn_phdr.p_offset;
        dynamic_size.* = dyn_phdr.p_filesz;
        ctx.debug("PT_DYNAMIC at offset {d} size {d}, dynstr at offset {d} size {d}", .{ dyn_phdr.p_offset, dyn_phdr.p_filesz, dynstr_offset.*, strsz });
        return;
    }
}

fn isSharedObjectBasename(name: []const u8) bool {
    // Accept lib*.so and lib*.so.<version...>
    if (!std.mem.startsWith(u8, name, "lib")) return false;
    if (std.mem.endsWith(u8, name, ".so")) return true;
    return std.mem.indexOf(u8, name, ".so.") != null;
}

fn readSectionName(
    allocator: std.mem.Allocator,
    file: *const std.Io.File,
    file_size: u64,
    shstr_offset: u64,
    name_offset: u32,
) ![]u8 {
    if (shstr_offset >= file_size or name_offset >= file_size) {
        return ElfError.SectionHeaderOverflow;
    }

    // Both are smaller than a file's size, so this cannot overflow.
    const total_offset = shstr_offset + name_offset;
    if (total_offset >= file_size) {
        return ElfError.SectionHeaderOverflow;
    }

    var name_buf: [256]u8 = undefined;
    const bytes_read = try file.readPositionalAll(path_mod.currentIo(), &name_buf, total_offset);
    if (bytes_read == 0) return ElfError.FileSystem;

    var end: usize = 0;
    while (end < bytes_read and name_buf[end] != 0) : (end += 1) {}

    if (end == bytes_read) return ElfError.CorruptData;

    return allocator.dupe(u8, name_buf[0..end]);
}

/// Load an ELF string table safely from file
fn loadElfStringTable(file: *const std.Io.File, allocator: std.mem.Allocator, offset: u64, size: u64, file_size: u64) ![]u8 {
    if (offset > file_size) {
        return ElfError.SectionHeaderOverflow;
    }
    const remaining = file_size - offset;
    if (size > remaining) {
        return ElfError.SectionHeaderOverflow;
    }
    const buf = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(buf);
    // The file was long enough above, so a short read means it shrank.
    if (try file.readPositionalAll(path_mod.currentIo(), buf, offset) < buf.len) return ElfError.CorruptData;
    return buf;
}

test "scanElfMetadata returns ElfError.FileTooSmall for tiny file" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    // Create a tiny file in the test environment
    const tiny_file = try test_env.tmp.dir.createFile(path_mod.currentIo(), "tiny", .{});
    defer tiny_file.close(path_mod.currentIo());
    try tiny_file.writeStreamingAll(path_mod.currentIo(), &[_]u8{ 0x7f, 0x45 }); // Not enough for ELF header

    const real_path = try test_env.tmp.dir.realPathFileAlloc(path_mod.currentIo(), "tiny", std.testing.allocator);
    defer std.testing.allocator.free(real_path);
    const result = scanElfMetadata(&test_env.ctx, real_path);
    try std.testing.expectError(ElfError.InvalidInput, result);
}

test "readElfType handles little-endian ELF headers" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const elf_file = try test_env.tmp.dir.createFile(path_mod.currentIo(), "tiny-le.elf", .{});
    defer elf_file.close(path_mod.currentIo());

    var header: [18]u8 = @splat(0);
    header[0] = 0x7f;
    header[1] = 'E';
    header[2] = 'L';
    header[3] = 'F';
    header[std.elf.EI_CLASS] = std.elf.ELFCLASS64;
    header[std.elf.EI_DATA] = std.elf.ELFDATA2LSB;
    header[16] = 0x02; // ET_EXEC, little-endian
    header[17] = 0x00;
    try elf_file.writeStreamingAll(path_mod.currentIo(), &header);

    const real_path = try test_env.tmp.dir.realPathFileAlloc(path_mod.currentIo(), "tiny-le.elf", std.testing.allocator);
    defer std.testing.allocator.free(real_path);

    try std.testing.expectEqual(std.elf.ET.EXEC, (try readElfType(real_path)).?);
}

test "readElfType handles big-endian ELF headers" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    const elf_file = try test_env.tmp.dir.createFile(path_mod.currentIo(), "tiny-be.elf", .{});
    defer elf_file.close(path_mod.currentIo());

    var header: [18]u8 = @splat(0);
    header[0] = 0x7f;
    header[1] = 'E';
    header[2] = 'L';
    header[3] = 'F';
    header[std.elf.EI_CLASS] = std.elf.ELFCLASS64;
    header[std.elf.EI_DATA] = std.elf.ELFDATA2MSB;
    header[16] = 0x00;
    header[17] = 0x03; // ET_DYN, big-endian
    try elf_file.writeStreamingAll(path_mod.currentIo(), &header);

    const real_path = try test_env.tmp.dir.realPathFileAlloc(path_mod.currentIo(), "tiny-be.elf", std.testing.allocator);
    defer std.testing.allocator.free(real_path);

    try std.testing.expectEqual(std.elf.ET.DYN, (try readElfType(real_path)).?);
}

test "scanElfMetadata returns ElfError.InvalidMagic for non-ELF file" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }

    // Create a file with enough size but invalid magic in the test environment
    const bad_file = try test_env.tmp.dir.createFile(path_mod.currentIo(), "bad", .{});
    defer bad_file.close(path_mod.currentIo());
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    try bad_file.writeStreamingAll(path_mod.currentIo(), &buf);

    const real_path = try test_env.tmp.dir.realPathFileAlloc(path_mod.currentIo(), "bad", std.testing.allocator);
    defer std.testing.allocator.free(real_path);
    const result = scanElfMetadata(&test_env.ctx, real_path);
    try std.testing.expectError(ElfError.InvalidInput, result);
}

test "scanElfMetadata with actual dependencies and sonames" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    // Test case 1: Library with multiple dependencies (libtest.so)
    {
        const libtest_path = test_helpers.elfFixture("libtest.so");
        var result = try scanElfMetadata(&test_env.ctx, libtest_path);
        defer {
            for (result.deps.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.deps.deinit();

            for (result.provisions.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.provisions.deinit();
        }

        // Check dependencies - libtest.so depends on libz.so.1, libssl.so.3, and libc.so
        try std.testing.expectEqual(@as(usize, 3), result.deps.items.len);

        // Check that all dependencies have the correct type
        for (result.deps.items) |dep| {
            try std.testing.expectEqual(pkg.DependencyType.elf_needed, dep.dep_type);
            try std.testing.expect(std.mem.eql(u8, dep.resource, "libc.so") or
                std.mem.eql(u8, dep.resource, "libssl.so.3") or
                std.mem.eql(u8, dep.resource, "libz.so.1"));
        }

        // libtest.so doesn't have a SONAME, so basename fallback is used
        try std.testing.expectEqual(@as(usize, 1), result.provisions.items.len);
        try std.testing.expectEqualStrings("libtest.so", result.provisions.items[0].resource);
        try std.testing.expectEqual(pkg.ProvisionType.elf_soname, result.provisions.items[0].prov_type);
    }

    // Test case 2: Library with a SONAME (libsoname.so)
    {
        const libsoname_path = test_helpers.elfFixture("libsoname.so");
        var result = try scanElfMetadata(&test_env.ctx, libsoname_path);
        defer {
            for (result.deps.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.deps.deinit();

            for (result.provisions.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.provisions.deinit();
        }

        // Check dependencies - libsoname.so depends only on libc.so
        try std.testing.expectEqual(@as(usize, 1), result.deps.items.len);
        try std.testing.expectEqualStrings("libc.so", result.deps.items[0].resource);
        try std.testing.expectEqual(pkg.DependencyType.elf_needed, result.deps.items[0].dep_type);

        // Check SONAME - libsoname.so has SONAME "libcustom.so.1"
        try std.testing.expectEqual(@as(usize, 1), result.provisions.items.len);
        try std.testing.expectEqualStrings("libcustom.so.1", result.provisions.items[0].resource);
        try std.testing.expectEqual(pkg.ProvisionType.elf_soname, result.provisions.items[0].prov_type);
    }

    // Test case 3: Library with minimal dependencies (libempty.so)
    {
        const libempty_path = test_helpers.elfFixture("libempty.so");
        var result = try scanElfMetadata(&test_env.ctx, libempty_path);
        defer {
            for (result.deps.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.deps.deinit();

            for (result.provisions.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.provisions.deinit();
        }

        // Check dependencies - libempty.so depends only on libc.so
        try std.testing.expectEqual(@as(usize, 1), result.deps.items.len);
        try std.testing.expectEqualStrings("libc.so", result.deps.items[0].resource);
        try std.testing.expectEqual(pkg.DependencyType.elf_needed, result.deps.items[0].dep_type);

        // libempty.so doesn't have a SONAME, so basename fallback is used
        try std.testing.expectEqual(@as(usize, 1), result.provisions.items.len);
        try std.testing.expectEqualStrings("libempty.so", result.provisions.items[0].resource);
        try std.testing.expectEqual(pkg.ProvisionType.elf_soname, result.provisions.items[0].prov_type);
    }

    // Test case 4: Binary with interpreter (dummy)
    {
        const dummy_path = test_helpers.elfFixture("dummy");
        var result = try scanElfMetadata(&test_env.ctx, dummy_path);
        defer {
            for (result.deps.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.deps.deinit();

            for (result.provisions.items) |item| {
                var owned = item;
                owned.deinit(test_env.ctx.allocator);
            }
            result.provisions.deinit();
        }

        // Check dependencies - dummy depends on libc.so and has an interpreter
        try std.testing.expectEqual(@as(usize, 2), result.deps.items.len);

        // Find the regular dependency and interpreter
        var found_libc = false;
        var found_interpreter = false;

        for (result.deps.items) |dep| {
            if (std.mem.eql(u8, dep.resource, "libc.so")) {
                found_libc = true;
                try std.testing.expectEqual(pkg.DependencyType.elf_needed, dep.dep_type);
            } else if (std.mem.eql(u8, dep.resource, test_helpers.fixture_interpreter)) {
                found_interpreter = true;
                try std.testing.expectEqual(pkg.DependencyType.elf_interpreter, dep.dep_type);
            }
        }

        try std.testing.expect(found_libc);
        try std.testing.expect(found_interpreter);
    }
}

test "scanElfMetadata records the interpreter and dependencies without section headers" {
    const test_helpers = @import("test_helpers.zig");
    var test_env = try test_helpers.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const allocator = std.testing.allocator;
    const io = path_mod.currentIo();

    var src = try path_mod.openExistingFile(test_helpers.elfFixture("dummy"));
    defer src.close(io);
    const size = (try src.stat(io)).size;
    const bytes = try allocator.alloc(u8, @intCast(size));
    defer allocator.free(bytes);
    _ = try src.readPositionalAll(io, bytes, 0);

    // Remove the section header table, so no `.dynamic` section can be
    // found, and leave the program headers (and their PT_INTERP) in place.
    const ehdr = std.elf.Elf64_Ehdr;
    std.mem.writeInt(u64, bytes[@offsetOf(ehdr, "e_shoff")..][0..8], 0, .little);
    std.mem.writeInt(u16, bytes[@offsetOf(ehdr, "e_shentsize")..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[@offsetOf(ehdr, "e_shnum")..][0..2], 0, .little);
    std.mem.writeInt(u16, bytes[@offsetOf(ehdr, "e_shstrndx")..][0..2], 0, .little);

    const target = try std.fs.path.join(allocator, &.{ test_env.path, "no-dynamic" });
    defer allocator.free(target);
    var out = try std.Io.Dir.createFileAbsolute(io, target, .{});
    try out.writeStreamingAll(io, bytes);
    out.close(io);

    var result = try scanElfMetadata(&test_env.ctx, target);
    defer {
        for (result.deps.items) |item| {
            var owned = item;
            owned.deinit(test_env.ctx.allocator);
        }
        result.deps.deinit();

        for (result.provisions.items) |item| {
            var owned = item;
            owned.deinit(test_env.ctx.allocator);
        }
        result.provisions.deinit();
    }

    // The section headers are gone, so both the interpreter and the library
    // dependencies must come from the program headers: PT_INTERP and a
    // PT_DYNAMIC/DT_STRTAB/DT_NEEDED walk.
    var found_interpreter = false;
    var found_libc = false;
    for (result.deps.items) |dep| {
        if (dep.dep_type == pkg.DependencyType.elf_interpreter) {
            try std.testing.expectEqualStrings(test_helpers.fixture_interpreter, dep.resource);
            found_interpreter = true;
        } else if (dep.dep_type == pkg.DependencyType.elf_needed) {
            if (std.mem.eql(u8, dep.resource, "libc.so")) found_libc = true;
        }
    }
    try std.testing.expect(found_interpreter);
    try std.testing.expect(found_libc);
}

/// An ELF file for this machine that is only a header, with a section table
/// of `shnum` sections at `shoff` whose names are in section `shstrndx`.
fn writeHeaderOnlyElf(dir: std.Io.Dir, name: []const u8, shoff: u64, shnum: u16, shstrndx: u16) !void {
    var header: std.elf.Elf64_Ehdr = std.mem.zeroes(std.elf.Elf64_Ehdr);
    header.e_ident[0..4].* = "\x7fELF".*;
    header.e_ident[std.elf.EI_CLASS] = std.elf.ELFCLASS64;
    header.e_ident[std.elf.EI_DATA] = std.elf.ELFDATA2LSB;
    header.e_shoff = shoff;
    header.e_shentsize = @sizeOf(std.elf.Elf64_Shdr);
    header.e_shnum = shnum;
    header.e_shstrndx = shstrndx;
    try dir.writeFile(path_mod.currentIo(), .{ .sub_path = name, .data = std.mem.asBytes(&header) });
}

fn expectSectionTableRefused(shoff: u64, shnum: u16, shstrndx: u16) !void {
    const th = @import("test_helpers.zig");
    var test_env = try th.createTestEnv();
    defer {
        test_env.cleanup();
        std.testing.allocator.destroy(test_env);
    }
    const ctx = &test_env.ctx;
    try writeHeaderOnlyElf(test_env.tmp.dir, "damaged.so", shoff, shnum, shstrndx);
    const file_path = try std.fs.path.join(ctx.allocator, &.{ test_env.path, "damaged.so" });
    defer ctx.allocator.free(file_path);
    try std.testing.expectError(ElfError.SectionHeaderOverflow, scanElfMetadata(ctx, file_path));
    try errors.expectExplained(ctx, ElfError.SectionHeaderOverflow, .{ .subject = "damaged.so", .details = "section header offset exceeds file size" });
}

test "a section table whose offset overflows is refused, not read as no dependencies" {
    try expectSectionTableRefused(std.math.maxInt(u64) - 10, 2, 1);
}

test "a section table that ends past the largest offset is refused" {
    try expectSectionTableRefused(std.math.maxInt(u64) - 10, 1, 0);
}

test "a section table outside the file is refused when no section holds its names" {
    try expectSectionTableRefused(4096, 2, 5);
}
