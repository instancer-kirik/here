const std = @import("std");
const fs_compat = @import("fs_compat.zig");
const system = @import("core/system.zig");
const print = std.debug.print;
const Allocator = std.mem.Allocator;

pub const Error = error{
    Network,
    Parse,
    UnsafeName,
    NoBackend,
    NotATool,
    InstallFailed,
    FileSystem,
    OutOfMemory,
};

const body_limit: usize = 2 * 1024 * 1024;

pub const Hit = struct {
    name: []u8,
    version: []u8,
    description: []u8,
    bins: []u8,
    publisher: []u8,
    /// Publisher recorded at install time, when the registry publisher has changed.
    changed_from: ?[]u8 = null,
    allocator: Allocator,

    pub fn deinit(self: *Hit) void {
        self.allocator.free(self.name);
        self.allocator.free(self.version);
        self.allocator.free(self.description);
        self.allocator.free(self.bins);
        self.allocator.free(self.publisher);
        if (self.changed_from) |previous| self.allocator.free(previous);
    }

    pub fn menuId(self: Hit, allocator: Allocator) ![]u8 {
        if (self.changed_from) |previous| {
            return std.fmt.allocPrint(allocator, "npm/{s} {s} (owner changed: {s} -> {s})", .{ self.name, self.version, previous, self.publisher });
        }
        return std.fmt.allocPrint(allocator, "npm/{s} {s}", .{ self.name, self.version });
    }

    pub fn menuDescription(self: Hit, allocator: Allocator) ![]u8 {
        if (self.publisher.len > 0 and self.description.len > 0) {
            return std.fmt.allocPrint(allocator, "{s} (bin: {s}, publisher: {s})", .{ self.description, self.bins, self.publisher });
        }
        if (self.publisher.len > 0) {
            return std.fmt.allocPrint(allocator, "bin: {s}, publisher: {s}", .{ self.bins, self.publisher });
        }
        if (self.description.len > 0) {
            return std.fmt.allocPrint(allocator, "{s} (bin: {s})", .{ self.description, self.bins });
        }
        return std.fmt.allocPrint(allocator, "bin: {s}", .{self.bins});
    }
};

pub fn validPackageName(name: []const u8) bool {
    if (name.len == 0 or name.len > 214) return false;
    if (name[0] == '@') {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return false;
        if (slash < 2 or slash + 1 >= name.len) return false;
        if (std.mem.indexOfScalar(u8, name[slash + 1 ..], '/') != null) return false;
        return validNameBody(name[1..slash]) and validNameBody(name[slash + 1 ..]);
    }
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    return validNameBody(name);
}

/// Exact package lookup. A package with no `bin` is a library and returns null.
/// Network and parse failures also return null so one registry miss cannot blank the menu.
pub fn lookup(allocator: Allocator, query: []const u8) ?Hit {
    if (!validPackageName(query)) return null;
    const url = packageUrl(allocator, query) catch return null;
    defer allocator.free(url);
    const body = curlAlloc(allocator, url) catch return null;
    defer allocator.free(body);
    const parsed = parseLatest(allocator, body, query) catch return null;
    if (parsed) |found| {
        var hit = found;
        notePublisher(allocator, &hit);
        return hit;
    }
    return null;
}

pub fn install(allocator: Allocator, name: []const u8) Error!void {
    if (!validPackageName(name)) return Error.UnsafeName;
    const backend = chooseBackend() orelse {
        print("❌ No bun, pnpm, or npm on PATH\n", .{});
        return Error.NoBackend;
    };
    const offered = lookup(allocator, name) orelse {
        print("❌ {s} is not an npm package with a command\n", .{name});
        return Error.NotATool;
    };
    var hit = offered;
    defer hit.deinit();

    var argv_buf: [4][]const u8 = undefined;
    const argv = globalArgv(.install, backend, name, &argv_buf) orelse return Error.NoBackend;
    if (!runInherited(allocator, argv)) return Error.InstallFailed;
    writeRecord(allocator, hit.name, hit.version, hit.publisher, backend) catch |err| {
        print("⚠️  Installed {s}, but the local record was not saved: {}\n", .{ name, err });
    };
}

pub fn installedVersion(allocator: Allocator, name: []const u8) ?[]u8 {
    const version = readField(allocator, name, "version") orelse return null;
    if (!validVersion(version)) {
        allocator.free(version);
        return null;
    }
    return version;
}

pub fn updateInstalled(allocator: Allocator) void {
    const root = recordsRoot(allocator) orelse return;
    defer allocator.free(root);
    var dir = fs_compat.openDirAbsolute(root, .{}) catch return;
    defer dir.close();

    var it = dir.iterate();
    var announced = false;
    while (it.next() catch return) |entry| {
        if (entry.kind != .directory) continue;
        const leaf = allocator.dupe(u8, entry.name) catch continue;
        defer allocator.free(leaf);
        const name = readFieldIn(allocator, root, leaf, "name") orelse continue;
        defer allocator.free(name);
        const backend = readFieldIn(allocator, root, leaf, "backend") orelse continue;
        defer allocator.free(backend);
        if (!validPackageName(name) or !knownBackend(backend)) continue;

        if (!announced) {
            print("\n📦 Updating npm packages...\n", .{});
            announced = true;
        }
        var argv_buf: [4][]const u8 = undefined;
        const argv = globalArgv(.update, backend, name, &argv_buf) orelse continue;
        if (!runInherited(allocator, argv)) continue;
        if (lookup(allocator, name)) |found| {
            var hit = found;
            defer hit.deinit();
            writeRecord(allocator, hit.name, hit.version, hit.publisher, backend) catch {};
        }
    }
}

pub fn listInstalled(allocator: Allocator) void {
    const root = recordsRoot(allocator) orelse return;
    defer allocator.free(root);
    var dir = fs_compat.openDirAbsolute(root, .{}) catch return;
    defer dir.close();

    var it = dir.iterate();
    var announced = false;
    while (it.next() catch return) |entry| {
        if (entry.kind != .directory) continue;
        const leaf = allocator.dupe(u8, entry.name) catch continue;
        defer allocator.free(leaf);
        const name = readFieldIn(allocator, root, leaf, "name") orelse continue;
        defer allocator.free(name);
        const version = readFieldIn(allocator, root, leaf, "version") orelse continue;
        defer allocator.free(version);
        const backend = readFieldIn(allocator, root, leaf, "backend") orelse continue;
        defer allocator.free(backend);
        if (!announced) {
            print("\n📦 npm:\n", .{});
            announced = true;
        }
        print("  {s} {s} ({s})\n", .{ name, version, backend });
    }
}

pub fn parseLatest(allocator: Allocator, body: []const u8, query: []const u8) Error!?Hit {
    if (!validPackageName(query)) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return Error.Parse;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    const name_val = obj.get("name") orelse return null;
    if (name_val != .string or !std.mem.eql(u8, name_val.string, query)) return null;
    const ver_val = obj.get("version") orelse return null;
    if (ver_val != .string or !validVersion(ver_val.string)) return null;

    const bins = binNames(allocator, obj.get("bin"), name_val.string) orelse return null;
    errdefer allocator.free(bins);
    const description = try copyClean(allocator, stringField(obj, "description"), 180);
    errdefer allocator.free(description);
    const publisher = try copyPublisher(allocator, publisherOf(parsed.value));
    errdefer allocator.free(publisher);
    const name = try allocator.dupe(u8, name_val.string);
    errdefer allocator.free(name);
    const version = try allocator.dupe(u8, ver_val.string);

    return .{
        .name = name,
        .version = version,
        .description = description,
        .bins = bins,
        .publisher = publisher,
        .allocator = allocator,
    };
}

const GlobalKind = enum { install, update };

fn globalArgv(kind: GlobalKind, backend: []const u8, name: []const u8, buf: *[4][]const u8) ?[]const []const u8 {
    if (!knownBackend(backend)) return null;
    buf[0] = backend;
    buf[1] = switch (kind) {
        .install => if (std.mem.eql(u8, backend, "npm")) "install" else "add",
        .update => "update",
    };
    buf[2] = "-g";
    buf[3] = name;
    return buf;
}

fn chooseBackend() ?[]const u8 {
    if (system.commandExists("bun")) return "bun";
    if (system.commandExists("pnpm")) return "pnpm";
    if (system.commandExists("npm")) return "npm";
    return null;
}

fn knownBackend(name: []const u8) bool {
    return std.mem.eql(u8, name, "bun") or std.mem.eql(u8, name, "pnpm") or std.mem.eql(u8, name, "npm");
}

fn runInherited(allocator: Allocator, argv: []const []const u8) bool {
    print("🚀 Running: ", .{});
    for (argv, 0..) |part, i| {
        if (i > 0) print(" ", .{});
        print("{s}", .{part});
    }
    print("\n", .{});

    var child = fs_compat.Child.init(argv, allocator);
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    const term = child.spawnAndWait() catch return false;
    return switch (term) {
        .Exited => |code| code == 0,
        else => false,
    };
}

fn notePublisher(allocator: Allocator, hit: *Hit) void {
    const saved = readField(allocator, hit.name, "publisher") orelse return;
    if (hit.publisher.len == 0 or std.mem.eql(u8, saved, hit.publisher)) {
        allocator.free(saved);
        return;
    }
    hit.changed_from = saved;
}

fn writeRecord(allocator: Allocator, name: []const u8, version: []const u8, publisher: []const u8, backend: []const u8) !void {
    const dir = try packageDir(allocator, name);
    defer allocator.free(dir);
    try fs_compat.cwd().makePath(dir);
    try writeLeaf(allocator, dir, "name", name);
    try writeLeaf(allocator, dir, "version", version);
    try writeLeaf(allocator, dir, "publisher", publisher);
    try writeLeaf(allocator, dir, "backend", backend);
}

fn writeLeaf(allocator: Allocator, dir: []const u8, leaf: []const u8, contents: []const u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, leaf });
    defer allocator.free(path);
    try fs_compat.writeFileAll(path, contents);
}

fn readField(allocator: Allocator, name: []const u8, leaf: []const u8) ?[]u8 {
    if (!validPackageName(name)) return null;
    const root = recordsRoot(allocator) orelse return null;
    defer allocator.free(root);
    const stored = storageLeaf(allocator, name) catch return null;
    defer allocator.free(stored);
    return readFieldIn(allocator, root, stored, leaf);
}

fn readFieldIn(allocator: Allocator, root: []const u8, stored: []const u8, leaf: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ root, stored, leaf }) catch return null;
    defer allocator.free(path);
    const body = fs_compat.readFileAlloc(allocator, path, 512) catch return null;
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 256) {
        allocator.free(body);
        return null;
    }
    if (trimmed.ptr == body.ptr and trimmed.len == body.len) return body;
    const owned = allocator.dupe(u8, trimmed) catch {
        allocator.free(body);
        return null;
    };
    allocator.free(body);
    return owned;
}

fn recordsRoot(allocator: Allocator) ?[]u8 {
    const home = fs_compat.getenv("HOME") orelse return null;
    return std.fmt.allocPrint(allocator, "{s}/.local/share/here/npm", .{home}) catch null;
}

fn packageDir(allocator: Allocator, name: []const u8) ![]u8 {
    const root = recordsRoot(allocator) orelse return Error.FileSystem;
    defer allocator.free(root);
    const leaf = try storageLeaf(allocator, name);
    defer allocator.free(leaf);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, leaf });
}

fn storageLeaf(allocator: Allocator, name: []const u8) ![]u8 {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return allocator.dupe(u8, name);
    var out = try allocator.alloc(u8, name.len + 1);
    @memcpy(out[0..slash], name[0..slash]);
    @memcpy(out[slash .. slash + 2], "__");
    @memcpy(out[slash + 2 ..], name[slash + 1 ..]);
    return out;
}

fn packageUrl(allocator: Allocator, name: []const u8) ![]u8 {
    if (name[0] == '@') {
        const slash = std.mem.indexOfScalar(u8, name, '/').?;
        return std.fmt.allocPrint(allocator, "https://registry.npmjs.org/@{s}%2F{s}/latest", .{ name[1..slash], name[slash + 1 ..] });
    }
    return std.fmt.allocPrint(allocator, "https://registry.npmjs.org/{s}/latest", .{name});
}

fn binNames(allocator: Allocator, value: ?std.json.Value, package_name: []const u8) ?[]u8 {
    const bin = value orelse return null;
    if (bin == .string) {
        if (bin.string.len == 0) return null;
        return allocator.dupe(u8, commandName(package_name)) catch null;
    }
    if (bin != .object) return null;

    var out = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer out.deinit(allocator);
    var it = bin.object.iterator();
    var count: usize = 0;
    while (it.next()) |entry| {
        if (count == 8) break;
        if (!validBin(entry.key_ptr.*)) continue;
        if (out.items.len > 0) out.appendSlice(allocator, ", ") catch return null;
        out.appendSlice(allocator, entry.key_ptr.*) catch return null;
        count += 1;
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return out.toOwnedSlice(allocator) catch null;
}

fn commandName(package_name: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, package_name, '/') orelse return package_name;
    return package_name[slash + 1 ..];
}

fn publisherOf(value: std.json.Value) []const u8 {
    if (value != .object) return "";
    const user = value.object.get("_npmUser") orelse return "";
    if (user != .object) return "";
    return stringField(user.object, "name");
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = obj.get(key) orelse return "";
    if (value != .string) return "";
    return value.string;
}

fn copyPublisher(allocator: Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " ");
    if (trimmed.len == 0 or trimmed.len > 80) return allocator.dupe(u8, "");
    for (trimmed) |c| {
        if (c < 0x20 or c == '(' or c == ')' or c == 0x7f) return allocator.dupe(u8, "");
    }
    return allocator.dupe(u8, trimmed);
}

fn copyClean(allocator: Allocator, raw: []const u8, max: usize) ![]u8 {
    var out = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer out.deinit(allocator);
    for (raw) |c| {
        if (out.items.len >= max) break;
        if (c == '\n' or c == '\r' or c == '\t') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(allocator, ' ');
            continue;
        }
        if (c < 0x20) continue;
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

fn validNameBody(name: []const u8) bool {
    if (name.len == 0 or name.len > 214) return false;
    if (name[0] == '.' or name[0] == '_') return false;
    for (name) |c| {
        const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return std.mem.indexOf(u8, name, "..") == null;
}

fn validVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > 64) return false;
    for (version) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '+' or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn validBin(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-') return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-' or c == '+';
        if (!ok) return false;
    }
    return true;
}

fn curlAlloc(allocator: Allocator, url: []const u8) Error![]u8 {
    const argv = [_][]const u8{ "curl", "-fsSL", "--max-time", "20", "-H", "User-Agent: here", url };
    const result = fs_compat.Child.run(.{
        .allocator = allocator,
        .argv = &argv,
    }) catch return Error.Network;
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    switch (result.term) {
        .Exited => |code| if (code != 0) {
            allocator.free(result.stdout);
            return Error.Network;
        },
        else => {
            allocator.free(result.stdout);
            return Error.Network;
        },
    }
    if (result.stdout.len > body_limit) {
        allocator.free(result.stdout);
        return Error.Parse;
    }
    return result.stdout;
}

const supabase_doc =
    \\{"name":"supabase","version":"3.5.0","description":"Supabase CLI","bin":{"supabase":"dist/supabase.js"},"_npmUser":{"name":"GitHub Actions"}}
;

test "supabase document is a command with its publisher" {
    const found = try parseLatest(std.testing.allocator, supabase_doc, "supabase");
    var hit = found.?;
    defer hit.deinit();
    try std.testing.expectEqualStrings("supabase", hit.name);
    try std.testing.expectEqualStrings("3.5.0", hit.version);
    try std.testing.expectEqualStrings("supabase", hit.bins);
    try std.testing.expectEqualStrings("GitHub Actions", hit.publisher);
    try std.testing.expectEqualStrings("Supabase CLI", hit.description);

    const id = try hit.menuId(std.testing.allocator);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("npm/supabase 3.5.0", id);

    const line = try hit.menuDescription(std.testing.allocator);
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings("Supabase CLI (bin: supabase, publisher: GitHub Actions)", line);
}

test "a library with no bin is not a package row" {
    const react =
        \\{"name":"react","version":"19.0.0","description":"react","_npmUser":{"name":"fb"}}
    ;
    try std.testing.expect(try parseLatest(std.testing.allocator, react, "react") == null);
}

test "a string bin uses the package's command name" {
    const cowsay =
        \\{"name":"cowsay","version":"1.6.0","description":"cows","bin":"cli.js","_npmUser":{"name":"pi"}}
    ;
    var hit = (try parseLatest(std.testing.allocator, cowsay, "cowsay")).?;
    defer hit.deinit();
    try std.testing.expectEqualStrings("cowsay", hit.bins);
}

test "scoped command name and package name checks" {
    const scoped =
        \\{"name":"@supabase/cli","version":"1.0.0","description":"cli","bin":"dist/cli.js","_npmUser":{"name":"supabase"}}
    ;
    var hit = (try parseLatest(std.testing.allocator, scoped, "@supabase/cli")).?;
    defer hit.deinit();
    try std.testing.expectEqualStrings("cli", hit.bins);
    try std.testing.expect(validPackageName("supabase"));
    try std.testing.expect(validPackageName("@supabase/cli"));
    try std.testing.expect(!validPackageName("Supabase"));
    try std.testing.expect(!validPackageName("../supabase"));
    try std.testing.expect(!validPackageName("@scope"));
}

test "owner change is part of the menu id" {
    var hit = Hit{
        .name = try std.testing.allocator.dupe(u8, "supabase"),
        .version = try std.testing.allocator.dupe(u8, "3.5.0"),
        .description = try std.testing.allocator.dupe(u8, "Supabase CLI"),
        .bins = try std.testing.allocator.dupe(u8, "supabase"),
        .publisher = try std.testing.allocator.dupe(u8, "other"),
        .changed_from = try std.testing.allocator.dupe(u8, "GitHub Actions"),
        .allocator = std.testing.allocator,
    };
    defer hit.deinit();
    const id = try hit.menuId(std.testing.allocator);
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("npm/supabase 3.5.0 (owner changed: GitHub Actions -> other)", id);
}
