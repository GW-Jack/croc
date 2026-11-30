//! Content identity for compiler application-cache compatibility.
//!
//! This is separate from the version displayed to people. A dirty compiler
//! source edit must invalidate artifacts even when the Git revision is equal.
//! The build stages the declared source tree and passes every extra file with
//! a stable logical name. Absolute paths, timestamps, and Git state are absent
//! from the digest. The tool's Run step must declare those inputs as well.
//! With `--dep-file`, the tool lists every source it read, in sorted order,
//! as a Make depfile, for a Run step that reads a directory it cannot declare
//! file by file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const NamedFile = struct { name: []const u8, path: []const u8 };
/// A file under the source root: its path for opening, and the name with `/`
/// separators that the digest and the sort order use.
const SourceFile = struct { path: []const u8, name: []u8 };

/// Hash declared source, toolchain, dependency, and semantic option inputs.
pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    var source_root: ?[]const u8 = null;
    var zig_exe: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var dep_file: ?[]const u8 = null;
    var files: std.ArrayList(NamedFile) = .empty;
    var options: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) {
        const flag = args[i];
        i += 1;
        if (i == args.len) return error.MissingArgument;
        if (std.mem.eql(u8, flag, "--source-root")) {
            if (source_root != null) return error.DuplicateArgument;
            source_root = args[i];
        } else if (std.mem.eql(u8, flag, "--zig-exe")) {
            if (zig_exe != null) return error.DuplicateArgument;
            zig_exe = args[i];
        } else if (std.mem.eql(u8, flag, "--output")) {
            if (output != null) return error.DuplicateArgument;
            output = args[i];
        } else if (std.mem.eql(u8, flag, "--dep-file")) {
            if (dep_file != null) return error.DuplicateArgument;
            dep_file = args[i];
        } else if (std.mem.eql(u8, flag, "--option")) {
            try options.append(allocator, args[i]);
        } else if (std.mem.eql(u8, flag, "--file")) {
            if (i + 1 == args.len) return error.MissingArgument;
            try files.append(allocator, .{ .name = args[i], .path = args[i + 1] });
            i += 1;
        } else return error.UnknownArgument;
        i += 1;
    }
    const source_root_path = source_root orelse return error.MissingSourceRoot;
    const output_path = output orelse return error.MissingOutput;
    var root = try std.Io.Dir.cwd().openDir(init.io, source_root_path, .{ .iterate = true });
    defer root.close(init.io);
    const sources = try sortedSources(allocator, init.io, root);
    const digest = try identity(allocator, init.io, root, sources, zig_exe orelse return error.MissingZigExecutable, files.items, options.items);
    if (dep_file) |path| try writeDepFile(allocator, init.io, path, source_root_path, sources);
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    try out.writer.writeAll("//! Generated compiler compatibility identity.\n\n");
    try out.writer.writeAll("pub const compiler_compatibility_hash: [32]u8 = .{");
    for (digest, 0..) |byte, index| {
        try out.writer.print("{s}0x{x:0>2}", .{ if (index == 0) " " else ", ", byte });
    }
    try out.writer.writeAll(" };\n");
    const hex = std.fmt.bytesToHex(digest, .lower);
    try out.writer.print("pub const compiler_compatibility_id = \"{s}\";\n", .{hex});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output_path, .data = out.written() });
}

fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn lessFile(_: void, left: NamedFile, right: NamedFile) bool {
    return lessString({}, left.name, right.name);
}

fn field(hasher: *Sha256, value: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(value.len), .little);
    hasher.update(&length);
    hasher.update(value);
}

fn count(hasher: *Sha256, value: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @intCast(value), .little);
    hasher.update(&bytes);
}

fn fileDigest(allocator: Allocator, io: std.Io, directory: std.Io.Dir, path: []const u8) std.Io.Dir.ReadFileAllocError![32]u8 {
    const contents = try directory.readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(contents);
    var digest: [32]u8 = undefined;
    Sha256.hash(contents, &digest, .{});
    return digest;
}

/// Every regular file under `root`, sorted by its `/`-separated name. Relative
/// names participate in the identity so membership and renames invalidate the
/// cache too, and the sort makes the order the same on every host platform.
fn sortedSources(allocator: Allocator, io: std.Io, root: std.Io.Dir) SourceWalkError![]SourceFile {
    var sources: std.ArrayList(SourceFile) = .empty;
    var walker = try root.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .file => {
                const path = try allocator.dupe(u8, entry.path);
                const name = try allocator.dupe(u8, path);
                std.mem.replaceScalar(u8, name, '\\', '/');
                try sources.append(allocator, .{ .path = path, .name = name });
            },
            .directory => {},
            .block_device,
            .character_device,
            .named_pipe,
            .sym_link,
            .unix_domain_socket,
            .whiteout,
            .door,
            .event_port,
            .unknown,
            => return error.NonRegularSourceInput,
        }
    }
    std.mem.sort(SourceFile, sources.items, {}, struct {
        fn less(_: void, left: SourceFile, right: SourceFile) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.less);
    return sources.toOwnedSlice(allocator);
}

const SourceWalkError = std.Io.Dir.SelectiveWalker.Error || std.Io.Dir.OpenError || error{NonRegularSourceInput};

fn identity(allocator: Allocator, io: std.Io, root: std.Io.Dir, sources: []const SourceFile, zig_exe: []const u8, files: []NamedFile, options: [][]const u8) IdentityError![32]u8 {
    var hasher = Sha256.init(.{});
    field(&hasher, "roc-compiler-compatibility-v1");
    field(&hasher, @import("builtin").zig_version_string);
    field(&hasher, &try fileDigest(allocator, io, .cwd(), zig_exe));

    field(&hasher, "source-files");
    count(&hasher, sources.len);
    for (sources) |source| {
        field(&hasher, source.name);
        field(&hasher, &try fileDigest(allocator, io, root, source.path));
    }

    field(&hasher, "named-dependencies");
    count(&hasher, files.len);
    std.mem.sort(NamedFile, files, {}, lessFile);
    for (files, 0..) |file, index| {
        if (index > 0 and std.mem.eql(u8, files[index - 1].name, file.name)) return error.DuplicateFileIdentity;
        field(&hasher, file.name);
        field(&hasher, &try fileDigest(allocator, io, .cwd(), file.path));
    }
    field(&hasher, "semantic-options");
    count(&hasher, options.len);
    std.mem.sort([]const u8, options, {}, lessString);
    for (options) |option| field(&hasher, option);
    return hasher.finalResult();
}

const IdentityError = std.Io.Dir.ReadFileAllocError || error{DuplicateFileIdentity};

/// Write a Make depfile naming every source under `source_root`, in the order
/// of `sources`. Zig adds a depfile's paths to the Run step's cache manifest
/// in the order listed, and the manifest's digest names the output directory,
/// so the sorted order keeps that directory the same on every machine. Zig
/// ignores the target, so it is a fixed name rather than the output path.
fn writeDepFile(allocator: Allocator, io: std.Io, path: []const u8, source_root: []const u8, sources: []const SourceFile) DepFileError!void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("compiler_identity:");
    for (sources) |source| {
        try out.writer.writeAll(" \\\n  ");
        try writeDepPath(&out.writer, try std.fs.path.join(allocator, &.{ source_root, source.path }));
    }
    try out.writer.writeAll("\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

const DepFileError = std.Io.Dir.WriteFileError || std.Io.Writer.Error || Allocator.Error || error{UnrepresentableDepFilePath};

/// Write a prerequisite path the way Zig's `DepTokenizer` reads it back. In a
/// prerequisite only `\ ` is an escape, for a space; every other byte, `#`,
/// `$` and Windows backslashes included, stands for itself. A line break or a
/// tab ends a prerequisite, and a backslash before a space would read as that
/// escape, so a path holding either has no depfile spelling.
fn writeDepPath(writer: *std.Io.Writer, path: []const u8) DepFileError!void {
    for (path, 0..) |byte, index| switch (byte) {
        ' ' => {
            if (index > 0 and path[index - 1] == '\\') return error.UnrepresentableDepFilePath;
            try writer.writeAll("\\ ");
        },
        '\n', '\r', '\t' => return error.UnrepresentableDepFilePath,
        else => try writer.writeByte(byte),
    };
}

test "sources come back sorted by name whatever order the directory lists them in" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Created out of order; `.` sorts before `/`, so a.zig precedes a/c.zig.
    for ([_][]const u8{ "b.zig", "a/c.zig", "a.zig", "a/b/d.zig" }) |path| {
        if (std.fs.path.dirname(path)) |dir| try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const sources = try sortedSources(arena.allocator(), io, tmp.dir);
    const expected = [_][]const u8{ "a.zig", "a/b/d.zig", "a/c.zig", "b.zig" };
    try std.testing.expectEqual(expected.len, sources.len);
    for (expected, sources) |name, source| try std.testing.expectEqualStrings(name, source.name);
}

test "a depfile path reads back through Zig's tokenizer" {
    const gpa = std.testing.allocator;
    const paths = [_][]const u8{ "/opt/zig/lib/std/std.zig", "/a dir/with #hash/$dollar.zig", "C:\\zig\\lib\\c.zig" };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.writeAll("compiler_identity:");
    for (paths) |path| {
        try out.writer.writeAll(" \\\n  ");
        try writeDepPath(&out.writer, path);
    }
    try out.writer.writeAll("\n");
    var tokens: std.Build.Cache.DepTokenizer = .{ .bytes = out.written() };
    var resolved: std.ArrayList(u8) = .empty;
    defer resolved.deinit(gpa);
    try std.testing.expect(tokens.next().? == .target);
    for (paths) |path| {
        const token = tokens.next().?;
        resolved.clearRetainingCapacity();
        switch (token) {
            .prereq => |bytes| try resolved.appendSlice(gpa, bytes),
            .prereq_must_resolve => try token.resolve(gpa, &resolved),
            .target,
            .target_must_resolve,
            .incomplete_quoted_prerequisite,
            .incomplete_target,
            .invalid_target,
            .bad_target_escape,
            .expected_dollar,
            .continuation_eol,
            .incomplete_escape,
            .expected_colon,
            => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqualStrings(path, resolved.items);
    }
    try std.testing.expect(tokens.next() == null);
}

test "a depfile path refuses what the tokenizer cannot read back" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.UnrepresentableDepFilePath, writeDepPath(&writer, "a\nb"));
    try std.testing.expectError(error.UnrepresentableDepFilePath, writeDepPath(&writer, "a\tb"));
    try std.testing.expectError(error.UnrepresentableDepFilePath, writeDepPath(&writer, "a\\ b"));
}

test "length-delimited fields distinguish ambiguous input concatenation" {
    var left = Sha256.init(.{});
    field(&left, "ab");
    field(&left, "c");
    var right = Sha256.init(.{});
    field(&right, "a");
    field(&right, "bc");
    try std.testing.expect(!std.mem.eql(u8, &left.finalResult(), &right.finalResult()));
}
