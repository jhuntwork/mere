//! Where a profile file's `package` nodes sit in its text.
//!
//! The KDL parser returns values but no source positions. `mere profile lock`
//! needs positions so it can change a file's package entries and leave
//! everything else (comments, blank lines, order, other nodes) as written.
//! This scanner reads only as much KDL as that needs: tokens, nodes,
//! children blocks, comments, slashdash and line continuations. It runs on
//! text the parser has already accepted, and a caller checks its result
//! against the parser's before using it.

const std = @import("std");

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const PackageNode = struct {
    /// The node from its first byte (a type annotation or the name) to the
    /// end of its last entry, not counting a terminator or trailing comment.
    span: Span,
    /// The first argument's token, quotes included, when there is one.
    first_arg: ?Span,
};

pub const ProfileLayout = struct {
    /// The non-commented `package` nodes in the first `profile` node's
    /// children, in file order.
    packages: []PackageNode,
    /// The offset of the `}` that closes the profile's children.
    close_brace: usize,

    pub fn deinit(self: *ProfileLayout, allocator: std.mem.Allocator) void {
        allocator.free(self.packages);
    }
};

pub const ScanError = error{ OutOfMemory, Unsupported };

/// Find the package nodes of the first top-level `profile` node with a
/// children block. Unsupported means the text has no such node or uses
/// syntax this scanner does not follow; the caller then leaves the layout
/// alone.
pub fn scanProfile(allocator: std.mem.Allocator, input: []const u8) ScanError!ProfileLayout {
    var scanner = Scanner{ .input = input, .allocator = allocator };
    defer scanner.packages.deinit(allocator);
    _ = try scanner.parseNodes(0, .top);
    const close = scanner.profile_close orelse return error.Unsupported;
    return .{
        .packages = try scanner.packages.toOwnedSlice(allocator),
        .close_brace = close,
    };
}

const TokenKind = enum {
    word,
    open_brace,
    close_brace,
    semicolon,
    newline,
    slashdash,
    equals,
    open_paren,
    close_paren,
    eof,
};

const Token = struct {
    kind: TokenKind,
    start: usize,
    end: usize,
};

/// What a block's nodes are scanned for.
const BlockRole = enum {
    /// The document's top level: look for the profile node.
    top,
    /// The profile's children: record package nodes.
    profile,
    /// Anything else, or anything commented out: record nothing.
    other,
};

const Scanner = struct {
    input: []const u8,
    allocator: std.mem.Allocator,
    pos: usize = 0,
    pending: ?Token = null,
    packages: std.ArrayList(PackageNode) = .empty,
    profile_close: ?usize = null,
    seen_profile: bool = false,

    fn peek(self: *Scanner) ScanError!Token {
        if (self.pending == null) self.pending = try self.lex();
        return self.pending.?;
    }

    fn next(self: *Scanner) ScanError!Token {
        const token = try self.peek();
        self.pending = null;
        return token;
    }

    /// Read nodes until the end of the block: `}` inside a block, the end
    /// of input at the top. Returns the offset of the closing `}`.
    fn parseNodes(self: *Scanner, depth: usize, role: BlockRole) ScanError!usize {
        while (true) {
            const token = try self.next();
            switch (token.kind) {
                .newline, .semicolon => continue,
                .eof => {
                    if (depth != 0) return error.Unsupported;
                    return token.start;
                },
                .close_brace => {
                    if (depth == 0) return error.Unsupported;
                    return token.start;
                },
                .slashdash => {
                    try self.skipLineSpace();
                    const first = try self.next();
                    _ = try self.parseNode(first, depth, .other);
                },
                else => _ = try self.parseNode(token, depth, role),
            }
        }
    }

    /// Newlines may follow a slashdash before what it comments out.
    fn skipLineSpace(self: *Scanner) ScanError!void {
        while ((try self.peek()).kind == .newline) _ = try self.next();
    }

    /// Read one node whose first token is `first`, recording it as `role`
    /// says. Leaves a `}` that ends the enclosing block unread.
    fn parseNode(self: *Scanner, first: Token, depth: usize, role: BlockRole) ScanError!void {
        var name = first;
        if (first.kind == .open_paren) {
            try self.expectAnnotationRest();
            name = try self.next();
        }
        if (name.kind != .word) return error.Unsupported;
        const name_text = self.input[name.start..name.end];

        // The parser reads the first `profile` node, so only that one counts.
        var children_role: BlockRole = .other;
        if (role == .top and !self.seen_profile and std.mem.eql(u8, name_text, "profile")) {
            self.seen_profile = true;
            children_role = .profile;
        }
        const is_package = role == .profile and std.mem.eql(u8, name_text, "package");

        var end = name.end;
        var first_arg: ?Span = null;
        var saw_entry = false;
        while (true) {
            const token = try self.peek();
            switch (token.kind) {
                .newline, .semicolon => {
                    _ = try self.next();
                    break;
                },
                .eof, .close_brace => break,
                .slashdash => {
                    _ = try self.next();
                    try self.skipLineSpace();
                    end = try self.parseEntry(depth, .other, null);
                },
                else => {
                    var value: ?Span = null;
                    end = try self.parseEntry(depth, children_role, &value);
                    if (!saw_entry) {
                        saw_entry = true;
                        first_arg = value;
                    }
                },
            }
        }

        if (is_package) {
            try self.packages.append(self.allocator, .{
                .span = .{ .start = first.start, .end = end },
                .first_arg = first_arg,
            });
        }
    }

    /// Read an argument, a property or a children block. `value` receives
    /// the token of a plain argument. Returns where the entry ends.
    fn parseEntry(self: *Scanner, depth: usize, children_role: BlockRole, value: ?*?Span) ScanError!usize {
        var token = try self.next();
        if (token.kind == .open_brace) {
            const close = try self.parseNodes(depth + 1, children_role);
            if (children_role == .profile) self.profile_close = close;
            return close + 1;
        }
        var annotated = false;
        if (token.kind == .open_paren) {
            try self.expectAnnotationRest();
            token = try self.next();
            annotated = true;
        }
        if (token.kind != .word) return error.Unsupported;
        if ((try self.peek()).kind == .equals) {
            if (annotated) return error.Unsupported;
            _ = try self.next();
            var prop_value = try self.next();
            if (prop_value.kind == .open_paren) {
                try self.expectAnnotationRest();
                prop_value = try self.next();
            }
            if (prop_value.kind != .word) return error.Unsupported;
            return prop_value.end;
        }
        if (value) |out| out.* = .{ .start = token.start, .end = token.end };
        return token.end;
    }

    /// The rest of a type annotation after `(`: a word and `)`.
    fn expectAnnotationRest(self: *Scanner) ScanError!void {
        if ((try self.next()).kind != .word) return error.Unsupported;
        if ((try self.next()).kind != .close_paren) return error.Unsupported;
    }

    fn lex(self: *Scanner) ScanError!Token {
        try self.skipSpace();
        const input = self.input;
        const start = self.pos;
        if (start >= input.len) return .{ .kind = .eof, .start = start, .end = start };
        const c = input[start];
        const single: ?TokenKind = switch (c) {
            '{' => .open_brace,
            '}' => .close_brace,
            ';' => .semicolon,
            '=' => .equals,
            '(' => .open_paren,
            ')' => .close_paren,
            else => null,
        };
        if (single) |kind| {
            self.pos += 1;
            return .{ .kind = kind, .start = start, .end = self.pos };
        }
        if (c == '\n' or c == '\r') {
            self.pos += if (c == '\r' and start + 1 < input.len and input[start + 1] == '\n') 2 else 1;
            return .{ .kind = .newline, .start = start, .end = self.pos };
        }
        if (c == '/' and start + 1 < input.len and input[start + 1] == '-') {
            self.pos += 2;
            return .{ .kind = .slashdash, .start = start, .end = self.pos };
        }
        if (c == '"') {
            try self.skipQuoted(0, .quoted);
        } else if (if (c == 'r') self.v1RawStringAt(start + 1) else null) |hashes| {
            // A KDL v1 raw string: r"..." or r#"..."#, which the parser
            // also accepts.
            self.pos += 1 + hashes;
            try self.skipQuoted(hashes, .v1_raw);
        } else if (c == '#') {
            var hashes: usize = 0;
            while (start + hashes < input.len and input[start + hashes] == '#') hashes += 1;
            if (start + hashes < input.len and input[start + hashes] == '"') {
                self.pos += hashes;
                try self.skipQuoted(hashes, .raw);
            } else {
                self.skipBare();
            }
        } else {
            self.skipBare();
            if (self.pos == start) return error.Unsupported;
        }
        return .{ .kind = .word, .start = start, .end = self.pos };
    }

    /// If a KDL v1 raw string's hashes and quote start at `offset`, the
    /// number of hashes.
    fn v1RawStringAt(self: *Scanner, offset: usize) ?usize {
        var hashes: usize = 0;
        while (offset + hashes < self.input.len and self.input[offset + hashes] == '#') hashes += 1;
        if (offset + hashes < self.input.len and self.input[offset + hashes] == '"') return hashes;
        return null;
    }

    const StringKind = enum {
        /// "...", with escapes; three quotes open a multi-line string.
        quoted,
        /// KDL v2 #"..."#: no escapes; three quotes open a multi-line string.
        raw,
        /// KDL v1 r"..." or r#"..."#: no escapes and no multi-line form.
        v1_raw,
    };

    /// Skip a string starting at its opening `"`, ending at a quote followed
    /// by `hashes` hashes.
    fn skipQuoted(self: *Scanner, hashes: usize, kind: StringKind) ScanError!void {
        const input = self.input;
        const multiline = kind != .v1_raw and std.mem.startsWith(u8, input[self.pos..], "\"\"\"");
        const quotes: usize = if (multiline) 3 else 1;
        self.pos += quotes;
        while (self.pos < input.len) {
            const c = input[self.pos];
            if (kind == .quoted and c == '\\') {
                self.pos += 2;
                continue;
            }
            if (c == '"' and self.closesQuoted(quotes, hashes)) {
                self.pos += quotes + hashes;
                return;
            }
            self.pos += 1;
        }
        return error.Unsupported;
    }

    fn closesQuoted(self: *Scanner, quotes: usize, hashes: usize) bool {
        const rest = self.input[self.pos..];
        if (rest.len < quotes + hashes) return false;
        for (rest[0..quotes]) |c| if (c != '"') return false;
        for (rest[quotes .. quotes + hashes]) |c| if (c != '#') return false;
        return true;
    }

    /// Skip a bare identifier, number or keyword.
    fn skipBare(self: *Scanner) void {
        const input = self.input;
        while (self.pos < input.len) {
            switch (input[self.pos]) {
                ' ', '\t', '\n', '\r', '{', '}', '(', ')', ';', '=', '"', '\\', '[', ']' => return,
                '/' => if (self.pos + 1 < input.len and (input[self.pos + 1] == '/' or input[self.pos + 1] == '*')) return,
                else => {},
            }
            self.pos += 1;
        }
    }

    /// Skip spaces, comments and line continuations, stopping at a newline
    /// that ends a node.
    fn skipSpace(self: *Scanner) ScanError!void {
        const input = self.input;
        while (self.pos < input.len) {
            const c = input[self.pos];
            if (c == ' ' or c == '\t') {
                self.pos += 1;
            } else if (std.mem.startsWith(u8, input[self.pos..], "\u{FEFF}")) {
                self.pos += 3;
            } else if (std.mem.startsWith(u8, input[self.pos..], "//")) {
                while (self.pos < input.len and input[self.pos] != '\n' and input[self.pos] != '\r') self.pos += 1;
            } else if (std.mem.startsWith(u8, input[self.pos..], "/*")) {
                try self.skipBlockComment();
            } else if (c == '\\') {
                // A continuation: the next newline does not end the node.
                self.pos += 1;
                try self.skipSpace();
                if (self.pos >= input.len) return;
                if (input[self.pos] == '\r') self.pos += 1;
                if (self.pos < input.len and input[self.pos] == '\n') self.pos += 1;
            } else {
                return;
            }
        }
    }

    fn skipBlockComment(self: *Scanner) ScanError!void {
        const input = self.input;
        var depth: usize = 0;
        while (self.pos < input.len) {
            if (std.mem.startsWith(u8, input[self.pos..], "/*")) {
                depth += 1;
                self.pos += 2;
            } else if (std.mem.startsWith(u8, input[self.pos..], "*/")) {
                depth -= 1;
                self.pos += 2;
                if (depth == 0) return;
            } else {
                self.pos += 1;
            }
        }
        return error.Unsupported;
    }
};

fn expectPackages(input: []const u8, expected: []const []const u8) !void {
    var layout = try scanProfile(std.testing.allocator, input);
    defer layout.deinit(std.testing.allocator);
    try std.testing.expectEqual(expected.len, layout.packages.len);
    for (expected, layout.packages) |text, node| {
        try std.testing.expectEqualStrings(text, input[node.span.start..node.span.end]);
    }
    try std.testing.expectEqual(@as(u8, '}'), input[layout.close_brace]);
}

test "scanProfile finds package nodes and skips comments and other nodes" {
    try expectPackages(
        \\// a project profile
        \\profile {
        \\    schema-version 1
        \\    /* the compiler */ package "zig" constraint=">=0.17" // pinned by hand
        \\    /- package "old"
        \\    package "make"; package "busybox"
        \\    other { package "nested" }
        \\}
        \\
    , &.{ "package \"zig\" constraint=\">=0.17\"", "package \"make\"", "package \"busybox\"" });
}

test "scanProfile follows strings, raw strings, continuations and one-line blocks" {
    try expectPackages(
        \\profile { package "a\"}" version=#"x"}"#; package r \
        \\    constraint=">=1" }
    , &.{ "package \"a\\\"}\" version=#\"x\"}\"#", "package r \\\n    constraint=\">=1\"" });
    try expectPackages("/- profile { package \"no\" }\nprofile {\n}\n", &.{});
    // A KDL v1 raw string may end in a backslash; a bare `r` is a name.
    try expectPackages("profile {\n    package r\"C:\\\" version=r#\"\"}\"#\n    package r\n}\n", &.{ "package r\"C:\\\" version=r#\"\"}\"#", "package r" });
}

test "scanProfile reports text it does not follow" {
    try std.testing.expectError(error.Unsupported, scanProfile(std.testing.allocator, "package \"a\"\n"));
    try std.testing.expectError(error.Unsupported, scanProfile(std.testing.allocator, "profile {\n    package \"a\n"));
}
