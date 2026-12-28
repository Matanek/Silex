const std = @import("std");
const builtin = @import("builtin");
const Ast = @import("../Ast.zig");
const Modules = @import("../Modules.zig");
const Reexports = @import("Reexports.zig");

pub fn findModule(self: anytype, name: []const u8) ?usize {
    for (self.index.providers, 0..) |provider, module| {
        if (std.mem.eql(u8, provider.name, name)) return module;
    }
    return null;
}

pub fn findAccessibleModule(self: anytype, name: []const u8, owner: usize) ?usize {
    const module = findModule(self, name) orelse return null;
    const provider = self.index.providers[module];
    if (!self.packages.canAccess(owner, provider.owner, provider.name)) return null;
    return module;
}

pub fn findOwnedModule(self: anytype, name: []const u8, owner: usize) ?usize {
    const module = findModule(self, name) orelse return null;
    return if (self.index.providers[module].owner == owner) module else null;
}

pub fn isAccessibleNamespace(self: anytype, name: []const u8, owner: usize) bool {
    for (self.index.providers) |provider| {
        if (!self.packages.canAccess(owner, provider.owner, provider.name)) continue;
        if (std.mem.eql(u8, provider.name, name)) return true;
        if (provider.name.len > name.len and std.mem.startsWith(u8, provider.name, name) and provider.name[name.len] == '.') return true;
    }
    return false;
}

pub fn isOwnedNamespace(self: anytype, name: []const u8, owner: usize) bool {
    for (self.index.providers) |provider| {
        if (provider.owner != owner) continue;
        if (std.mem.eql(u8, provider.name, name)) return true;
        if (provider.name.len > name.len and std.mem.startsWith(u8, provider.name, name) and provider.name[name.len] == '.') return true;
    }
    return false;
}

pub fn findProviderPath(self: anytype, path: []const u8) ?usize {
    for (self.index.providers, 0..) |provider, index| {
        if (samePath(provider.path, path, builtin.os.tag == .windows)) return index;
    }
    return null;
}

pub fn findProviderPathCanonical(self: anytype, path: []const u8) ?usize {
    return findProviderPathCanonicalIn(self, self.index, path);
}

fn findProviderPathCanonicalIn(self: anytype, index: Modules.Index, path: []const u8) ?usize {
    if (findProviderPath(.{ .index = index }, path)) |provider| return provider;
    const canonical_path = std.Io.Dir.cwd().realPathFileAlloc(
        self.io,
        path,
        self.allocator,
    ) catch return null;
    for (index.providers, 0..) |provider, provider_index| {
        const canonical_provider = std.Io.Dir.cwd().realPathFileAlloc(
            self.io,
            provider.path,
            self.allocator,
        ) catch continue;
        if (samePath(canonical_provider, canonical_path, builtin.os.tag == .windows)) return provider_index;
    }
    return null;
}

fn samePath(left: []const u8, right: []const u8, windows: bool) bool {
    if (left.len != right.len) return false;
    for (left, right) |left_character, right_character| {
        if (windows and isWindowsSeparator(left_character) and isWindowsSeparator(right_character)) continue;
        if (windows) {
            if (std.ascii.toLower(left_character) != std.ascii.toLower(right_character)) return false;
        } else if (left_character != right_character) return false;
    }
    return true;
}

fn isWindowsSeparator(character: u8) bool {
    return character == '/' or character == '\\';
}

pub fn findLocalFunction(program: Ast.Program, name: []const u8) bool {
    for (program.functions) |function| if (std.mem.eql(u8, function.name, name)) return true;
    return false;
}

pub fn longestAccessibleModulePrefix(self: anytype, path: []const u8, owner: usize) ?Reexports.Target {
    var end = path.len;
    while (true) {
        const prefix = path[0..end];
        if (findAccessibleModule(self, prefix, owner)) |module| {
            if (end == path.len) return .{
                .module = module,
                .declaration = @import("Names.zig").lastSegment(prefix),
            };
            return .{ .module = module, .declaration = path[end + 1 ..] };
        }
        end = std.mem.lastIndexOfScalar(u8, prefix, '.') orelse return null;
    }
}

test "compare Windows provider paths across separator and case spelling" {
    try std.testing.expect(samePath(
        "Tests\\Native\\DistributionSmoke.sx",
        "tests/Native/DistributionSmoke.sx",
        true,
    ));
    try std.testing.expect(!samePath("Tests\\Native\\DistributionSmoke.sx", "Tests/Native/DistributionSmoke.sx", false));
}

test "keep a relative entry path below the current package root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(
        "Tests/Catalogs.sx",
        try relativeInputPath(arena.allocator(), ".", "Tests/Catalogs.sx"),
    );
}

const Workers = @import("../Workers.zig");
const Packages = @import("../Packages.zig");

const Root = struct {
    package: *const Packages.Package,
    owner: usize,
    root: Packages.ModuleRoot,
    result: Modules.Error!Modules.Index = undefined,

    fn scan(self: Root, allocator: std.mem.Allocator, io: std.Io, excluded: []const []const u8) Modules.Error!Modules.Index {
        return Modules.discoverOwnedExcludingAs(allocator, io, self.root.path, self.package.name, self.owner, if (self.owner == 0) excluded else &.{}, self.root.origin);
    }
};

const Scanner = struct {
    io: std.Io,
    roots: []Root,
    excluded: []const []const u8,
    cursor: *std.atomic.Value(usize),
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(std.heap.page_allocator),

    fn run(self: *Scanner) void {
        while (true) {
            const i = self.cursor.fetchAdd(1, .monotonic);
            if (i >= self.roots.len) return;
            const root = &self.roots[i];
            root.result = root.scan(self.arena.allocator(), self.io, self.excluded);
        }
    }
};

fn scanRoots(allocator: std.mem.Allocator, io: std.Io, packages: []const Packages.Package, workers: u16) ![]Modules.Index {
    const excluded = try allocator.alloc([]const u8, packages.len - 1);
    for (packages[1..], excluded) |package, *root| root.* = package.root;
    var roots: std.ArrayList(Root) = .empty;
    for (packages, 0..) |*package, owner| {
        for (package.module_roots) |root| try roots.append(allocator, .{ .package = package, .owner = owner, .root = root });
    }
    const indexes = try allocator.alloc(Modules.Index, roots.items.len);
    const count = @min(Workers.max_count, workers, roots.items.len / 4);
    if (count < 2) {
        for (roots.items, indexes) |root, *index| index.* = try root.scan(allocator, io, excluded);
        return indexes;
    }
    var cursor = std.atomic.Value(usize).init(0);
    var scanners: [Workers.max_count]Scanner = undefined;
    for (scanners[0..count]) |*scanner| scanner.* = .{ .io = io, .roots = roots.items, .cursor = &cursor, .excluded = excluded };
    defer for (scanners[0..count]) |*scanner| scanner.arena.deinit();
    Workers.run(Scanner, scanners[0..count], Scanner.run);
    // Consume errors in graph order. Only durable strings leave the private
    // arenas, so the caller's allocator need not support concurrent use.
    for (roots.items, indexes) |root, *index| {
        const found = try root.result;
        const providers = try allocator.dupe(Modules.Provider, found.providers);
        for (providers) |*provider| {
            provider.name = try allocator.dupe(u8, provider.name);
            provider.path = try allocator.dupe(u8, provider.path);
            provider.local_prefix = try allocator.dupe(u8, provider.local_prefix);
        }
        index.* = .{ .providers = providers };
    }
    return indexes;
}

pub fn discoverProviders(self: anytype, input_path: []const u8) !Modules.Index {
    const indexes = try scanRoots(self.allocator, self.io, self.packages.packages, self.discovery_workers);
    const merges = try self.packages.moduleMerges(self.allocator);
    const discovered = Modules.combineWithMerges(self.allocator, indexes, merges) catch |err| switch (err) {
        error.DuplicateModule => {
            if (Modules.firstCollision(indexes, merges)) |collision| {
                if (namespaceParent(self.packages, collision)) |relationship| {
                    const message = try std.fmt.allocPrint(
                        self.allocator,
                        "parent package '{s}' owns module '{s}'; extension package '{s}' cannot provide the same module unless its exact extension permission enables merge",
                        .{ relationship.parent, collision.name, relationship.child },
                    );
                    return self.fail(.{ .offset = 0, .line = 1, .column = 1 }, message);
                }
            }
            return error.DuplicateModule;
        },
        else => |other| return other,
    };
    if (findProviderPathCanonicalIn(self, discovered, input_path) != null) return discovered;

    const package = self.packages.packages[0];
    const relative_path = try relativeInputPath(self.allocator, package.root, input_path);
    const relative_name = try Modules.moduleName(self.allocator, relative_path);
    const module_name = if (package.name) |name|
        try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, relative_name })
    else
        relative_name;
    const relative_directory = try Modules.moduleDirectoryName(self.allocator, relative_path);
    const local_prefix = if (package.name) |name|
        if (relative_directory.len == 0)
            try self.allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ name, relative_directory })
    else
        relative_directory;
    if (discovered.find(module_name) != null) return error.DuplicateModule;
    const entry_provider = [_]Modules.Provider{.{
        .name = module_name,
        .path = try self.allocator.dupe(u8, input_path),
        .local_prefix = local_prefix,
        .file = 0,
        .owner = 0,
        .origin = .entry,
    }};
    const entry_index: Modules.Index = .{ .providers = &entry_provider };
    return Modules.combine(self.allocator, &.{ discovered, entry_index });
}

fn relativeInputPath(allocator: std.mem.Allocator, root: []const u8, input: []const u8) ![]const u8 {
    if (std.mem.eql(u8, root, ".") and !std.fs.path.isAbsolute(input)) {
        return allocator.dupe(u8, input);
    }
    return std.fs.path.relative(allocator, ".", null, root, input);
}

const NamespaceRelationship = struct {
    parent: []const u8,
    child: []const u8,
};

fn namespaceParent(packages: anytype, collision: Modules.Collision) ?NamespaceRelationship {
    return namespaceParentOrdered(packages, collision.left_owner, collision.right_owner, collision.name) orelse
        namespaceParentOrdered(packages, collision.right_owner, collision.left_owner, collision.name);
}

fn namespaceParentOrdered(packages: anytype, parent_owner: usize, child_owner: usize, module_name: []const u8) ?NamespaceRelationship {
    if (parent_owner >= packages.packages.len or child_owner >= packages.packages.len) return null;
    const parent_name = packages.packages[parent_owner].name orelse return null;
    const child_name = packages.packages[child_owner].name orelse return null;
    if (!std.mem.eql(u8, child_name, module_name)) return null;
    const separator = std.mem.lastIndexOfScalar(u8, child_name, '.') orelse return null;
    if (!std.mem.eql(u8, parent_name, child_name[0..separator])) return null;
    return .{ .parent = parent_name, .child = child_name };
}

test "parallel discovery retains provider ownership and reports the first failing root" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var roots: [16]Packages.ModuleRoot = undefined;
    var packages: [16]Packages.Package = undefined;
    for (&packages, &roots, 0..) |*package, *root, i| {
        const name = try std.fmt.allocPrint(allocator, "P{d}", .{i});
        try temporary.dir.createDirPath(io, name);
        try temporary.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ name, "Item.sx" }), .data = "" });
        const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, name });
        root.* = .{ .path = path, .origin = if (i % 2 == 0) .portable else .platform };
        package.* = .{
            .name = name,
            .version = null,
            .origin = if (i == 0) .project else .workspace_link,
            .root = path,
            .module_roots = roots[i..][0..1],
            .inactive_modules = &.{},
            .dependencies = &.{},
        };
    }
    const serial = try scanRoots(allocator, io, &packages, 1);
    const parallel = try scanRoots(allocator, io, &packages, 4);
    try std.testing.expectEqualDeep(serial, parallel);
    for (parallel, 0..) |index, owner| {
        try std.testing.expectEqual(@as(usize, 1), index.providers.len);
        try std.testing.expectEqual(owner, index.providers[0].owner);
    }
    try temporary.dir.writeFile(io, .{ .sub_path = "P2/bad-name.sx", .data = "" });
    roots[8].path = try std.fs.path.join(allocator, &.{ roots[8].path, "missing" });
    try std.testing.expectError(error.InvalidModulePath, scanRoots(allocator, io, &packages, 4));
    std.mem.swap(Packages.ModuleRoot, &roots[2], &roots[8]);
    try std.testing.expectError(error.FileNotFound, scanRoots(allocator, io, &packages, 4));
}
