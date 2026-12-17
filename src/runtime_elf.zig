//! What the dynamic loader needs from one ELF object, read from its section
//! headers: the libraries it needs, its SONAME and search paths, the symbols
//! it imports through relocations, and the symbols it exports, each with its
//! GNU symbol version.
//!
//! Only section-backed little-endian ELF64 for x86-64 and AArch64 is read.
//! An object without section headers, or of another class, byte order or
//! machine, is `error.UnsupportedElf`, so a caller can tell "nothing to
//! check" from "could not check". The strings returned are copied into the
//! caller's allocator, which should be an arena: nothing is freed piecemeal.

const std = @import("std");
const elf = std.elf;
const Allocator = std.mem.Allocator;

pub const Error = error{ UnsupportedElf, MalformedElf, OutOfMemory };

pub const Symbol = struct {
    name: []const u8,
    /// The GNU version the symbol is defined at or required at; null for
    /// an unversioned symbol or the base version.
    version: ?[]const u8 = null,
};

pub const Object = struct {
    machine: elf.EM,
    /// DT_NEEDED, in order.
    needed: std.ArrayList([]const u8) = .empty,
    soname: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
    rpath: ?[]const u8 = null,
    /// Undefined global (not weak) symbols that a RELA relocation refers to:
    /// those the loader must find for the object to start.
    imports: std.ArrayList(Symbol) = .empty,
    /// Defined global, weak and GNU-unique symbols of default or protected
    /// visibility, except hidden versioned definitions, which the loader
    /// skips.
    exports: std.ArrayList(Symbol) = .empty,
    /// Exports that a COPY relocation fills from a library at startup:
    /// extern data an executable keeps its own copy of. The loader must
    /// find each in a library other than the executable.
    copies: std.ArrayList(Symbol) = .empty,
};

// ELF64 layout, by offset. `std.elf` has the structures, but reading them by
// offset keeps every read bounds-checked against an untrusted file.
const ehdr_machine = 18;
const ehdr_phoff = 32;
const ehdr_shoff = 40;
const ehdr_phentsize = 54;
const ehdr_phnum = 56;
const ehdr_shentsize = 58;
const ehdr_shnum = 60;
const shdr_size = 64;
const shdr_type = 4;
const shdr_offset = 24;
const shdr_size_field = 32;
const shdr_link = 40;
const shdr_entsize = 56;
const phdr_size = 56;
const sym_size = 24;
const sym_info = 4;
const sym_other = 5;
const sym_shndx = 6;
const rela_size = 24;
const rela_type = 8; // the low half of r_info, little-endian
const rela_sym = 12; // the high half of r_info
const dyn_size = 16;
const versym_hidden = 0x8000;
const pt_dynamic = 2;

fn shType(t: elf.SHT) u32 {
    return @backingInt(t);
}

fn range(bytes: []const u8, offset: usize, size: usize) Error![]const u8 {
    if (offset > bytes.len or size > bytes.len - offset) return error.MalformedElf;
    return bytes[offset..][0..size];
}

fn read(comptime T: type, bytes: []const u8, offset: usize) Error!T {
    return std.mem.readInt(T, (try range(bytes, offset, @sizeOf(T)))[0..@sizeOf(T)], .little);
}

fn string(table: []const u8, offset: usize) Error![]const u8 {
    if (offset >= table.len) return error.MalformedElf;
    const rest = table[offset..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse return error.MalformedElf];
}

fn sectionData(bytes: []const u8, shdr: []const u8) Error![]const u8 {
    return range(bytes, try read(u64, shdr, shdr_offset), try read(u64, shdr, shdr_size_field));
}

fn sectionHeader(table: []const u8, index: usize) Error![]const u8 {
    return range(table, index * shdr_size, shdr_size);
}

/// Record the names of the version indices a version-definition
/// (`definitions`) or version-requirement section gives. Indices are local
/// to the object, so the map is per object.
fn readVersions(map: *std.AutoHashMap(u16, []const u8), data: []const u8, strings: []const u8, definitions: bool) Error!void {
    // Verdef: vd_ndx at 4, vd_aux at 12, vd_next at 16; its first Verdaux
    // names the version (vda_name at 0). Verneed: vn_cnt at 2, vn_aux at 8,
    // vn_next at 12; each Vernaux has vna_other (the index) at 6, vna_name
    // at 8 and vna_next at 12.
    var row = data;
    while (true) {
        const count = if (definitions) 1 else try read(u16, row, 2);
        const aux_offset = try read(u32, row, if (definitions) 12 else 8);
        if (aux_offset >= row.len) return error.MalformedElf;
        var aux = row[aux_offset..];
        for (0..count) |i| {
            const index = if (definitions) try read(u16, row, 4) else try read(u16, aux, 6);
            const name = try string(strings, try read(u32, aux, if (definitions) 0 else 8));
            try map.put(index & ~@as(u16, versym_hidden), name);
            if (i + 1 < count) {
                const next = try read(u32, aux, 12);
                if (next < 16 or next >= aux.len) return error.MalformedElf;
                aux = aux[next..];
            }
        }
        const next = try read(u32, row, if (definitions) 16 else 12);
        if (next == 0) break;
        if (next < 16 or next >= row.len) return error.MalformedElf;
        row = row[next..];
    }
}

/// Whether the program headers have a PT_DYNAMIC segment: whether the file
/// is dynamically linked, whatever its section headers say.
fn hasDynamicSegment(bytes: []const u8) Error!bool {
    const phnum = try read(u16, bytes, ehdr_phnum);
    if (phnum == 0 or try read(u16, bytes, ehdr_phentsize) != phdr_size) return error.UnsupportedElf;
    const programs = try range(bytes, try read(u64, bytes, ehdr_phoff), @as(usize, phnum) * phdr_size);
    for (0..phnum) |i| if (try read(u32, programs, i * phdr_size) == pt_dynamic) return true;
    return false;
}

/// Read what the loader needs from `bytes`. Null for a file that is not
/// ELF, and for a static ELF file, which needs nothing at startup.
pub fn inspect(a: Allocator, bytes: []const u8) Error!?Object {
    if (!std.mem.startsWith(u8, bytes, elf.MAGIC)) return null;
    if (bytes.len < 6 or bytes[elf.EI.CLASS] != elf.ELFCLASS64 or bytes[elf.EI.DATA] != elf.ELFDATA2LSB) return error.UnsupportedElf;
    const machine = std.enums.fromInt(elf.EM, try read(u16, bytes, ehdr_machine)) orelse return error.UnsupportedElf;
    if (machine != .X86_64 and machine != .AARCH64) return error.UnsupportedElf;
    var result = Object{ .machine = machine };

    const count = try read(u16, bytes, ehdr_shnum);
    if (count == 0) {
        // Without section headers only a static file can be classified.
        return if (try hasDynamicSegment(bytes)) error.UnsupportedElf else null;
    }
    if (try read(u16, bytes, ehdr_shentsize) != shdr_size) return error.UnsupportedElf;
    const table = try range(bytes, try read(u64, bytes, ehdr_shoff), @as(usize, count) * shdr_size);
    var dynsym_index: ?usize = null;
    var has_dynamic = false;
    for (0..count) |i| {
        const shdr = try sectionHeader(table, i);
        const kind = try read(u32, shdr, shdr_type);
        if (kind == shType(.DYNSYM)) dynsym_index = i;
        if (kind == shType(.DYNAMIC)) has_dynamic = true;
    }
    if (!has_dynamic) {
        // No .dynamic section. A PT_DYNAMIC segment then means the section
        // headers were stripped from a dynamic object, which cannot be read.
        return if (try hasDynamicSegment(bytes)) error.UnsupportedElf else null;
    }

    const dynsym = dynsym_index orelse return error.UnsupportedElf;
    const symhdr = try sectionHeader(table, dynsym);
    const symbols = try sectionData(bytes, symhdr);
    const strtab_index = try read(u32, symhdr, shdr_link);
    // Copied: the caller frees the file's bytes once this returns.
    const strings = try a.dupe(u8, try sectionData(bytes, try sectionHeader(table, strtab_index)));
    if (symbols.len % sym_size != 0 or try read(u64, symhdr, shdr_entsize) != sym_size) return error.MalformedElf;
    const relocated = try a.alloc(bool, symbols.len / sym_size);
    @memset(relocated, false);
    const copied = try a.alloc(bool, symbols.len / sym_size);
    @memset(copied, false);
    const copy_type: u32 = switch (machine) {
        .X86_64 => @backingInt(elf.R_X86_64.COPY),
        .AARCH64 => @backingInt(elf.R_AARCH64.COPY),
        else => unreachable,
    };
    var version_names = std.AutoHashMap(u16, []const u8).init(a);
    var versym: ?[]const u8 = null;

    for (0..count) |i| {
        const shdr = try sectionHeader(table, i);
        const link = try read(u32, shdr, shdr_link);
        const kind = try read(u32, shdr, shdr_type);
        if (kind == shType(.GNU_VERSYM)) {
            if (link == dynsym) versym = try sectionData(bytes, shdr);
        } else if (kind == shType(.GNU_VERDEF) or kind == shType(.GNU_VERNEED)) {
            if (link == strtab_index) try readVersions(&version_names, try sectionData(bytes, shdr), strings, kind == shType(.GNU_VERDEF));
        } else if (kind == shType(.REL)) {
            // REL is not used on x86-64 or AArch64; refuse rather than
            // miss imports.
            if (link == dynsym) return error.UnsupportedElf;
        } else if (kind == shType(.RELA)) {
            if (link != dynsym) continue;
            const data = try sectionData(bytes, shdr);
            if (data.len % rela_size != 0) return error.MalformedElf;
            for (0..data.len / rela_size) |j| {
                const index = try read(u32, data, j * rela_size + rela_sym);
                if (index >= relocated.len) return error.MalformedElf;
                if (index == 0) continue;
                relocated[index] = true;
                if (try read(u32, data, j * rela_size + rela_type) == copy_type) copied[index] = true;
            }
        } else if (kind == shType(.DYNAMIC)) {
            if (link != strtab_index) return error.UnsupportedElf;
            const data = try sectionData(bytes, shdr);
            if (data.len % dyn_size != 0) return error.MalformedElf;
            for (0..data.len / dyn_size) |j| {
                const value = try read(u64, data, j * dyn_size + 8);
                switch (try read(u64, data, j * dyn_size)) {
                    elf.DT_NULL => break,
                    elf.DT_NEEDED => try result.needed.append(a, try string(strings, value)),
                    elf.DT_SONAME => result.soname = try string(strings, value),
                    elf.DT_RPATH => result.rpath = try string(strings, value),
                    elf.DT_RUNPATH => result.runpath = try string(strings, value),
                    else => {},
                }
            }
        }
    }

    for (relocated, 0..) |is_relocated, i| {
        const row = symbols[i * sym_size ..];
        const bind = row[sym_info] >> 4;
        const visibility = row[sym_other] & 3;
        const undefined_symbol = try read(u16, row, sym_shndx) == elf.SHN_UNDEF;
        if (undefined_symbol) {
            // A weak import may stay unresolved; an unrelocated one is
            // never looked up.
            if (!is_relocated or bind != elf.STB_GLOBAL) continue;
        } else {
            if (bind != elf.STB_GLOBAL and bind != elf.STB_WEAK and bind != elf.STB_GNU_UNIQUE) continue;
            if (visibility != @backingInt(elf.STV.DEFAULT) and visibility != @backingInt(elf.STV.PROTECTED)) continue;
        }
        const raw_index = if (versym) |indices| try read(u16, indices, i * 2) else 0;
        // A hidden definition (`foo@OLD` beside, or instead of, `foo@@NEW`)
        // is skipped by musl's lookup, so it exports nothing.
        if (!undefined_symbol and raw_index & versym_hidden != 0) continue;
        // Index 0 is local and 1 the base version: neither names a version.
        const index = raw_index & ~@as(u16, versym_hidden);
        const symbol = Symbol{
            .name = try string(strings, try read(u32, row, 0)),
            .version = if (index > 1) version_names.get(index) orelse return error.MalformedElf else null,
        };
        if (undefined_symbol) {
            try result.imports.append(a, symbol);
        } else {
            try result.exports.append(a, symbol);
            if (copied[i]) try result.copies.append(a, symbol);
        }
    }
    return result;
}

test "runtime ELF rejects truncated and unsupported files" {
    const a = std.testing.allocator;
    try std.testing.expect(try inspect(a, "#!/bin/sh") == null);
    try std.testing.expectError(error.UnsupportedElf, inspect(a, "\x7fELF\x01\x01"));
    try std.testing.expectError(error.UnsupportedElf, inspect(a, "\x7fELF"));
    try std.testing.expectError(error.MalformedElf, inspect(a, "\x7fELF\x02\x01"));
}

test "runtime ELF skips a static file without section headers, not a dynamic one" {
    const a = std.testing.allocator;
    // An ELF64 x86-64 header with one program header and no sections.
    var bytes: [64 + phdr_size]u8 = @splat(0);
    @memcpy(bytes[0..4], elf.MAGIC);
    bytes[elf.EI.CLASS] = elf.ELFCLASS64;
    bytes[elf.EI.DATA] = elf.ELFDATA2LSB;
    std.mem.writeInt(u16, bytes[ehdr_machine..][0..2], @backingInt(elf.EM.X86_64), .little);
    std.mem.writeInt(u64, bytes[ehdr_phoff..][0..8], 64, .little);
    std.mem.writeInt(u16, bytes[ehdr_phentsize..][0..2], phdr_size, .little);
    std.mem.writeInt(u16, bytes[ehdr_phnum..][0..2], 1, .little);
    std.mem.writeInt(u32, bytes[64..][0..4], 1, .little); // PT_LOAD
    try std.testing.expect(try inspect(a, &bytes) == null);
    std.mem.writeInt(u32, bytes[64..][0..4], pt_dynamic, .little);
    try std.testing.expectError(error.UnsupportedElf, inspect(a, &bytes));
}
