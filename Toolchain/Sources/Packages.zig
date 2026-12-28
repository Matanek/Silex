const std = @import("std");
const build_options = @import("build_options");
const macho = std.macho;
const Modules = @import("Modules.zig");
const TargetModule = @import("Target.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    pub fn parse(text: []const u8) error{InvalidVersion}!Version {
        var parts: [3]u32 = undefined;
        var iterator = std.mem.splitScalar(u8, text, '.');
        for (&parts) |*part| {
            const component = iterator.next() orelse return error.InvalidVersion;
            if (component.len == 0 or (component.len > 1 and component[0] == '0')) return error.InvalidVersion;
            for (component) |character| if (!std.ascii.isDigit(character)) return error.InvalidVersion;
            part.* = std.fmt.parseInt(u32, component, 10) catch return error.InvalidVersion;
        }
        if (iterator.next() != null) return error.InvalidVersion;
        return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
    }

    pub fn order(left: Version, right: Version) std.math.Order {
        if (left.major != right.major) return std.math.order(left.major, right.major);
        if (left.minor != right.minor) return std.math.order(left.minor, right.minor);
        return std.math.order(left.patch, right.patch);
    }

    pub fn eql(left: Version, right: Version) bool {
        return left.order(right) == .eq;
    }
};

pub const Constraint = struct {
    kind: enum { exact, caret },
    version: Version,

    pub fn parse(text: []const u8) error{InvalidConstraint}!Constraint {
        if (text.len < 2 or (text[0] != '=' and text[0] != '^')) return error.InvalidConstraint;
        return .{
            .kind = if (text[0] == '=') .exact else .caret,
            .version = Version.parse(text[1..]) catch return error.InvalidConstraint,
        };
    }

    pub fn accepts(self: Constraint, candidate: Version) bool {
        if (self.kind == .exact) return self.version.eql(candidate);
        if (candidate.order(self.version) == .lt) return false;
        return candidate.major == self.version.major;
    }
};

pub const SilexRequirement = struct {
    text: []const u8,
    minimum: Version,
    maximum_exclusive: ?Version,

    pub fn parse(text: []const u8) error{InvalidRequirement}!SilexRequirement {
        var clauses = std.mem.splitScalar(u8, text, ' ');
        const minimum_clause = clauses.next() orelse return error.InvalidRequirement;
        if (!std.mem.startsWith(u8, minimum_clause, ">=") or minimum_clause.len == 2) {
            return error.InvalidRequirement;
        }
        const minimum = Version.parse(minimum_clause[2..]) catch return error.InvalidRequirement;
        const maximum_exclusive = if (clauses.next()) |maximum_clause| maximum: {
            if (!std.mem.startsWith(u8, maximum_clause, "<") or maximum_clause.len == 1) {
                return error.InvalidRequirement;
            }
            const maximum = Version.parse(maximum_clause[1..]) catch return error.InvalidRequirement;
            if (maximum.order(minimum) != .gt) return error.InvalidRequirement;
            break :maximum maximum;
        } else null;
        if (clauses.next() != null) return error.InvalidRequirement;
        return .{ .text = text, .minimum = minimum, .maximum_exclusive = maximum_exclusive };
    }

    pub fn accepts(self: SilexRequirement, version: Version) bool {
        if (version.order(self.minimum) == .lt) return false;
        if (self.maximum_exclusive) |maximum| return version.order(maximum) == .lt;
        return true;
    }
};

fn currentToolchainVersion() Version {
    return Version.parse(build_options.version) catch @panic("invalid Silex toolchain version");
}

fn constraintSymbol(constraint: Constraint) u8 {
    return if (constraint.kind == .exact) '=' else '^';
}

fn newest(current: ?Version, candidate: Version) Version {
    return if (current == null or candidate.order(current.?) == .gt) candidate else current.?;
}

pub const Dependency = struct {
    name: []const u8,
    package: usize,
    constraint: Constraint,
};

pub const Package = struct {
    name: ?[]const u8,
    version: ?Version,
    origin: Origin,
    extensions: []const ExtensionPolicy = &.{},
    catalogs: []const []const u8 = &.{},
    root: []const u8,
    module_roots: []const ModuleRoot,
    inactive_modules: []const []const u8,
    dependencies: []const Dependency,
    boundary_providers: []const BoundaryProvider = &.{},
};

pub const ExtensionPolicy = struct {
    name: []const u8,
    friend: bool = false,
    suite: bool = false,
    merge: bool = false,
};

pub const Origin = enum {
    project,
    workspace_link,
    user_link,
    installed,

    pub fn label(self: Origin) []const u8 {
        return switch (self) {
            .project => "project",
            .workspace_link => "workspace-link",
            .user_link => "user-link",
            .installed => "installed",
        };
    }
};

pub const BoundaryProvider = struct {
    name: []const u8,
    archive: ?[]const u8 = null,
    artifact_sha256: []const u8 = "",
    frameworks: []const []const u8,
    libraries: []const []const u8,
    requires: []const BoundaryProviderRequirement = &.{},
};

pub const BoundaryProviderRequirement = struct {
    package: []const u8,
    provider: []const u8,
};

pub const BoundaryProviderSelection = struct {
    owner: usize,
    provider: BoundaryProvider,
};

pub const ModuleRoot = struct {
    path: []const u8,
    origin: Modules.Origin,
};

pub const Graph = struct {
    packages: []const Package,
    explicit: bool,

    pub fn directDependencyForModule(self: Graph, owner: usize, module_name: []const u8) ?Dependency {
        var result: ?Dependency = null;
        for (self.packages[owner].dependencies) |dependency| {
            if (!belongsTo(module_name, dependency.name)) continue;
            if (result == null or dependency.name.len > result.?.name.len) result = dependency;
        }
        return result;
    }

    pub fn canAccess(self: Graph, owner: usize, provider: usize, module_name: []const u8) bool {
        if (owner == provider) return true;
        for (self.packages[owner].dependencies) |dependency| {
            if (dependency.package == provider and belongsTo(module_name, dependency.name)) return true;
        }
        const direct = self.directDependencyForModule(owner, module_name) orelse return false;
        if (!std.mem.eql(u8, direct.name, module_name) or provider >= self.packages.len) return false;
        const child_name = self.packages[direct.package].name orelse return false;
        if (!std.mem.eql(u8, child_name, direct.name)) return false;
        const policy = extensionPolicy(self.packages[provider].extensions, child_name) orelse return false;
        return policy.merge and std.mem.eql(u8, policy.name, child_name);
    }

    pub fn canAccessPackage(self: Graph, accessor: usize, provider: usize) bool {
        if (accessor == provider) return true;
        if (accessor >= self.packages.len or provider >= self.packages.len) return false;
        const accessor_name = self.packages[accessor].name orelse return false;
        const policy = extensionPolicy(self.packages[provider].extensions, accessor_name) orelse return false;
        return policy.friend;
    }

    pub fn canAccessMergedModule(self: Graph, accessor: usize, provider: usize, module_name: []const u8) bool {
        if (accessor == provider) return true;
        if (accessor >= self.packages.len or provider >= self.packages.len) return false;
        const child_name = self.packages[accessor].name orelse return false;
        if (!std.mem.eql(u8, child_name, module_name)) return false;
        const policy = extensionPolicy(self.packages[provider].extensions, child_name) orelse return false;
        return policy.merge and std.mem.eql(u8, policy.name, child_name);
    }

    pub fn canContributeToCatalog(self: Graph, contributor: usize, catalog_owner: usize, catalog: []const u8) bool {
        if (contributor >= self.packages.len or catalog_owner >= self.packages.len or contributor == catalog_owner) return false;
        if (self.packages[contributor].name == null or self.packages[catalog_owner].name == null) return false;

        var depends_on_owner = false;
        for (self.packages[contributor].dependencies) |dependency| {
            if (dependency.package != catalog_owner) continue;
            depends_on_owner = true;
            break;
        }
        if (!depends_on_owner) return false;

        for (self.packages[catalog_owner].catalogs) |allowed| {
            if (std.mem.eql(u8, allowed, catalog)) return true;
        }
        return false;
    }

    pub fn moduleMerges(self: Graph, allocator: Allocator) Allocator.Error![]const Modules.Merge {
        var result: std.ArrayList(Modules.Merge) = .empty;
        for (self.packages, 0..) |parent, parent_owner| {
            for (parent.extensions) |policy| {
                if (!policy.merge) continue;
                for (self.packages, 0..) |child, child_owner| {
                    const child_name = child.name orelse continue;
                    if (!std.mem.eql(u8, child_name, policy.name)) continue;
                    try result.append(allocator, .{
                        .name = policy.name,
                        .parent_owner = parent_owner,
                        .child_owner = child_owner,
                    });
                    break;
                }
            }
        }
        return result.toOwnedSlice(allocator);
    }

    pub fn label(self: Graph, package: usize) []const u8 {
        return self.packages[package].name orelse "application";
    }

    pub fn unavailableForTarget(self: Graph, owner: usize, module_name: []const u8) bool {
        for (self.packages, 0..) |package, provider| {
            if (provider != owner and !self.canAccess(owner, provider, module_name)) continue;
            for (package.inactive_modules) |inactive| {
                if (package.name) |prefix| {
                    if (module_name.len == prefix.len + 1 + inactive.len and
                        std.mem.startsWith(u8, module_name, prefix) and
                        module_name[prefix.len] == '.' and
                        std.mem.eql(u8, module_name[prefix.len + 1 ..], inactive)) return true;
                } else if (std.mem.eql(u8, inactive, module_name)) return true;
            }
        }
        return false;
    }

    pub fn boundaryProvider(self: Graph, owner: usize, library: []const u8) ?BoundaryProvider {
        if (owner >= self.packages.len) return null;
        const separator = std.mem.indexOfScalar(u8, library, '.') orelse return null;
        const name = library[separator + 1 ..];
        for (self.packages[owner].boundary_providers) |provider| {
            if (std.mem.eql(u8, provider.name, name)) return provider;
        }
        return null;
    }

    pub fn requiredBoundaryProvider(
        self: Graph,
        owner: usize,
        requirement: BoundaryProviderRequirement,
    ) ?BoundaryProviderSelection {
        if (owner >= self.packages.len) return null;
        const package = self.packages[owner];
        if (package.name != null and std.mem.eql(u8, package.name.?, requirement.package)) {
            for (package.boundary_providers) |provider| {
                if (std.mem.eql(u8, provider.name, requirement.provider)) {
                    return .{ .owner = owner, .provider = provider };
                }
            }
            return null;
        }
        for (self.packages[owner].dependencies) |dependency| {
            if (!std.mem.eql(u8, dependency.name, requirement.package)) continue;
            for (self.packages[dependency.package].boundary_providers) |provider| {
                if (std.mem.eql(u8, provider.name, requirement.provider)) {
                    return .{ .owner = dependency.package, .provider = provider };
                }
            }
            return null;
        }
        return null;
    }
};

pub const ManifestInfo = struct {
    name: []const u8,
    version: Version,
    repository: ?[]const u8,
    sources: []const u8,
    description: ?ManifestDescription,
    authors: []const []const u8,
    silex_requirement: SilexRequirement,
    extensions: []const ExtensionPolicy,
    catalogs: []const []const u8,
    dependencies: []const ManifestDependency,
    dev_dependencies: []const ManifestDependency,
    artifacts: []const ManifestArtifact = &.{},
    boundary_archives: []const []const u8 = &.{},
};

pub const ManifestArtifact = struct {
    target: []const u8,
    name: []const u8,
    path: []const u8,
    sha256: []const u8,
};

pub const LockedDependency = struct {
    name: []const u8,
    version: []const u8,
};

pub const LockedPackage = struct {
    name: []const u8,
    version: []const u8,
    publication_sha256: []const u8,
    source_sha256: []const u8,
    manifest_sha256: []const u8,
    dependencies: []const LockedDependency,
    artifacts: []const ManifestArtifact,
};

pub const ProjectLock = struct {
    schema: u8 = 1,
    manifest_sha256: []const u8,
    packages: []const LockedPackage,
};

pub const ManifestDescription = union(enum) {
    plain: []const u8,
    localized: []const Translation,

    pub const Translation = struct {
        language: []const u8,
        text: []const u8,
    };

    pub fn resolve(self: ManifestDescription, language: []const u8) []const u8 {
        return switch (self) {
            .plain => |text| text,
            .localized => |translations| resolve: {
                for (translations) |translation| {
                    if (std.ascii.eqlIgnoreCase(translation.language, language)) {
                        break :resolve translation.text;
                    }
                }
                if (std.mem.indexOfScalar(u8, language, '-')) |separator| {
                    const primary = language[0..separator];
                    for (translations) |translation| {
                        if (std.ascii.eqlIgnoreCase(translation.language, primary)) {
                            break :resolve translation.text;
                        }
                    }
                }
                for (translations) |translation| {
                    if (std.ascii.eqlIgnoreCase(translation.language, "en")) {
                        break :resolve translation.text;
                    }
                }
                unreachable;
            },
        };
    }
};

pub const ManifestDependency = struct {
    name: []const u8,
    constraint: Constraint,
};

pub const Result = struct {
    graph: Graph,
    diagnostic: ?[]const u8 = null,
};

const RawManifest = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    sources: ?[]const u8 = null,
    description: ?std.json.Value = null,
    authors: ?std.json.Value = null,
    extensions: ?std.json.Value = null,
    friends: ?std.json.Value = null,
    catalogs: ?std.json.Value = null,
    requires: ?std.json.Value = null,
    dependencies: ?std.json.Value = null,
    devDependencies: ?std.json.Value = null,
    boundary: ?std.json.Value = null,
    artifacts: ?std.json.Value = null,
};

const ParsedManifest = struct {
    name: ?[]const u8,
    version: ?Version,
    repository: ?[]const u8,
    sources: []const u8,
    description: ?ManifestDescription,
    authors: []const []const u8,
    extensions: []const ExtensionPolicy,
    catalogs: []const []const u8,
    silex_requirement: ?SilexRequirement,
    dependencies: []const ManifestDependency,
    dev_dependencies: []const ManifestDependency,
    boundary_providers: []const BoundaryProvider,
};

const State = enum { visiting, done };

const Builder = struct {
    package: Package,
    dependencies: std.ArrayList(Dependency) = .empty,
    state: State,
};

pub const Resolver = struct {
    allocator: Allocator,
    io: Io,
    global_root: ?[]const u8,
    target: TargetModule.Target,
    toolchain_version: Version = currentToolchainVersion(),
    workspace_links_root: ?[]const u8 = null,
    builders: std.ArrayList(Builder) = .empty,
    diagnostic: ?[]const u8 = null,
    include_dev_dependencies: bool = false,
    resolving_root_dev_dependency: bool = false,
    user_package_allowlist: ?[]const u8 = null,
    project_lock: ?ProjectLock = null,
    ignore_project_lock: bool = false,
    explicit_pin: ?LockedDependency = null,

    pub fn init(allocator: Allocator, io: Io, global_root: ?[]const u8) Resolver {
        return initForTarget(allocator, io, global_root, TargetModule.Target.host() orelse .macos_arm64);
    }

    pub fn initForTarget(allocator: Allocator, io: Io, global_root: ?[]const u8, target: TargetModule.Target) Resolver {
        return .{ .allocator = allocator, .io = io, .global_root = global_root, .target = target };
    }

    pub fn enableDevelopmentDependencies(self: *Resolver) void {
        self.include_dev_dependencies = true;
    }

    pub fn restrictUserPackages(self: *Resolver, allowlist: []const u8) void {
        self.user_package_allowlist = allowlist;
    }

    pub fn resolve(self: *Resolver, project_root: []const u8) !Graph {
        self.diagnostic = null;
        try self.rejectLegacy(project_root);
        const manifest_path = try std.fs.path.join(self.allocator, &.{ project_root, "Package.json" });
        const root_manifest = try self.loadOptional(manifest_path);
        self.project_lock = null;
        if (!self.ignore_project_lock) try self.loadProjectLock(project_root, manifest_path, root_manifest != null);
        if (root_manifest) |manifest| {
            try self.validateToolchain(manifest);
            try self.validateRootIdentity(manifest, project_root);
        }
        self.workspace_links_root = try self.findWorkspaceLinksRoot(project_root);
        const roots = try self.moduleRoots(
            project_root,
            if (root_manifest) |manifest| manifest.sources else null,
        );
        try self.builders.append(self.allocator, .{
            .package = .{
                .name = if (root_manifest) |manifest| manifest.name else null,
                .version = if (root_manifest) |manifest| manifest.version else null,
                .origin = .project,
                .extensions = if (root_manifest) |manifest| manifest.extensions else &.{},
                .catalogs = if (root_manifest) |manifest| manifest.catalogs else &.{},
                .root = project_root,
                .module_roots = roots.active,
                .inactive_modules = roots.inactive,
                .dependencies = &.{},
                .boundary_providers = if (root_manifest) |manifest| manifest.boundary_providers else &.{},
            },
            .state = .visiting,
        });

        if (root_manifest) |manifest| {
            try self.resolveDependencies(0, manifest.dependencies, false);
            if (self.include_dev_dependencies) {
                try self.resolveDependencies(0, manifest.dev_dependencies, true);
            }
        } else {
            if (self.workspace_links_root) |root| try self.resolveImplicitLinksAt(root, .workspace_link);
            if (try self.userLinksRoot()) |root| try self.resolveImplicitLinksAt(root, .user_link);
            try self.resolveImplicitGlobals();
        }
        self.builders.items[0].state = .done;
        try self.validateNamespaceExtensions();

        const packages = try self.allocator.alloc(Package, self.builders.items.len);
        for (self.builders.items, 0..) |*builder, index| {
            builder.package.dependencies = try builder.dependencies.toOwnedSlice(self.allocator);
            packages[index] = builder.package;
        }
        const graph: Graph = .{ .packages = packages, .explicit = root_manifest != null };
        try self.checkLockedGraph(graph);
        try self.validateBoundaryRequirements(graph);
        return graph;
    }

    fn checkLockedGraph(self: *Resolver, graph: Graph) !void {
        const lock = self.project_lock orelse return;
        if (graph.packages.len != lock.packages.len + 1) return self.fail("Silex.lock.json does not describe the complete project closure");
        for (lock.packages) |item| {
            var found: ?Package = null;
            for (graph.packages[1..]) |package| {
                if (package.name != null and std.mem.eql(u8, item.name, package.name.?)) {
                    found = package;
                    break;
                }
            }
            const package = found orelse return self.fail("Silex.lock.json contains a package absent from the project graph");
            if (package.origin == .workspace_link or package.origin == .user_link) continue;
            if (package.origin != .installed or !package.version.?.eql(Version.parse(item.version) catch unreachable) or
                package.dependencies.len != item.dependencies.len)
                return self.fail("Silex.lock.json does not match the selected package graph");
            for (package.dependencies) |dependency| {
                var edge_found = false;
                for (item.dependencies) |edge| {
                    if (!std.mem.eql(u8, edge.name, dependency.name)) continue;
                    const selected = graph.packages[dependency.package];
                    if (selected.origin == .workspace_link or selected.origin == .user_link or
                        std.mem.eql(u8, edge.version, try std.fmt.allocPrint(self.allocator, "{d}.{d}.{d}",
                            .{ selected.version.?.major, selected.version.?.minor, selected.version.?.patch })))
                        edge_found = true;
                }
                if (!edge_found) return self.fail("Silex.lock.json has an inconsistent dependency edge");
            }
        }
    }

    fn loadProjectLock(self: *Resolver, root: []const u8, manifest_path: []const u8, has_manifest: bool) !void {
        const path = try std.fs.path.join(self.allocator, &.{ root, "Silex.lock.json" });
        const source = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return self.fail("project lock cannot be read"),
        };
        const lock = std.json.parseFromSliceLeaky(ProjectLock, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch return self.fail("invalid Silex.lock.json; reinstall from the project to refresh it");
        const manifest_digest = fileSha256(self.allocator, self.io, manifest_path) catch
            return self.fail("project manifest cannot be checked against its lock");
        if (!has_manifest or lock.schema != 1 or lock.packages.len > 4096 or
            !std.mem.eql(u8, lock.manifest_sha256, manifest_digest))
            return self.fail("project manifest does not match Silex.lock.json; reinstall from the project to refresh it");
        for (lock.packages, 0..) |item, index| {
            _ = Version.parse(item.version) catch return self.fail("invalid Silex.lock.json package version");
            if (!Modules.validName(item.name) or !validSha256(item.publication_sha256) or !validSha256(item.source_sha256) or
                !validSha256(item.manifest_sha256)) return self.fail("invalid Silex.lock.json package entry");
            for (item.dependencies) |edge| {
                if (!Modules.validName(edge.name)) return self.fail("invalid Silex.lock.json dependency");
                _ = Version.parse(edge.version) catch return self.fail("invalid Silex.lock.json dependency version");
            }
            for (item.artifacts) |artifact| if (!validSha256(artifact.sha256))
                return self.fail("invalid Silex.lock.json artifact digest");
            for (lock.packages[0..index]) |previous| if (std.mem.eql(u8, previous.name, item.name))
                return self.fail("duplicate package in Silex.lock.json");
        }
        self.project_lock = lock;
    }

    fn lockedPackage(self: *Resolver, name: []const u8) ?LockedPackage {
        const lock = self.project_lock orelse return null;
        for (lock.packages) |item| if (std.mem.eql(u8, item.name, name)) return item;
        return null;
    }

    pub fn inspectPackage(self: *Resolver, package_root: []const u8) !ManifestInfo {
        self.diagnostic = null;
        try self.rejectLegacy(package_root);
        const path = try std.fs.path.join(self.allocator, &.{ package_root, "Package.json" });
        const source = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch {
            return self.fail("package manifest cannot be read");
        };
        return self.inspectManifestSource(source);
    }

    pub fn inspectManifestSource(self: *Resolver, source: []const u8) !ManifestInfo {
        self.diagnostic = null;
        const raw = std.json.parseFromSliceLeaky(RawManifest, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch return self.fail("invalid package manifest or unsupported field");
        const manifest = try self.parseManifestCore(raw);
        const name = manifest.name orelse return self.fail("an installable package requires name and version");
        const version = manifest.version orelse return self.fail("an installable package requires name and version");
        const requirement = manifest.silex_requirement orelse return self.fail(try std.fmt.allocPrint(
            self.allocator,
            "package '{s}@{d}.{d}.{d}' does not declare requires.silex",
            .{ name, version.major, version.minor, version.patch },
        ));
        try self.validateToolchain(manifest);
        const artifacts = try self.parsePublicationArtifacts(raw.artifacts);
        const boundary_archives = try self.parsePublicationBoundaryArchives(raw.boundary);
        return .{
            .name = name,
            .version = version,
            .repository = manifest.repository,
            .sources = manifest.sources,
            .description = manifest.description,
            .authors = manifest.authors,
            .silex_requirement = requirement,
            .extensions = manifest.extensions,
            .catalogs = manifest.catalogs,
            .dependencies = manifest.dependencies,
            .dev_dependencies = manifest.dev_dependencies,
            .artifacts = artifacts,
            .boundary_archives = boundary_archives,
        };
    }

    fn parsePublicationBoundaryArchives(self: *Resolver, value: ?std.json.Value) ![]const []const u8 {
        const targets = switch (value orelse return &.{}) {
            .object => |object| object,
            else => return self.fail("boundary must be an object keyed by target"),
        };
        var archives: std.ArrayList([]const u8) = .empty;
        var target_iterator = targets.iterator();
        while (target_iterator.next()) |target_entry| {
            _ = TargetModule.Target.parse(target_entry.key_ptr.*) catch
                return self.fail("boundary target is not supported");
            const declaration = switch (target_entry.value_ptr.*) {
                .object => |object| object,
                else => return self.fail("a boundary target must be an object"),
            };
            if (declaration.count() != 1) return self.fail("a boundary target accepts only providers");
            const providers = switch (declaration.get("providers") orelse
                return self.fail("a boundary target accepts only providers"))
            {
                .object => |object| object,
                else => return self.fail("boundary providers must be an object"),
            };
            var provider_iterator = providers.iterator();
            while (provider_iterator.next()) |provider_entry| {
                const provider = switch (provider_entry.value_ptr.*) {
                    .object => |object| object,
                    else => return self.fail("a boundary provider must be an object"),
                };
                if (provider.get("archive")) |archive_value| {
                    const path = switch (archive_value) {
                        .string => |text| text,
                        else => return self.fail("boundary archive must be a relative path string"),
                    };
                    if (!validRelativePath(path)) return self.fail("boundary archive must stay inside its package");
                    var duplicate = false;
                    for (archives.items) |existing| if (std.mem.eql(u8, existing, path)) {
                        duplicate = true;
                        break;
                    };
                    if (!duplicate) try archives.append(self.allocator, path);
                }
            }
        }
        return archives.toOwnedSlice(self.allocator);
    }

    fn parsePublicationArtifacts(self: *Resolver, value: ?std.json.Value) ![]const ManifestArtifact {
        const targets = switch (value orelse return &.{}) {
            .object => |object| object,
            else => return self.fail("artifacts must be an object keyed by target"),
        };
        var artifacts: std.ArrayList(ManifestArtifact) = .empty;
        var target_iterator = targets.iterator();
        while (target_iterator.next()) |target_entry| {
            _ = TargetModule.Target.parse(target_entry.key_ptr.*) catch
                return self.fail("artifact target is not supported");
            const entries = switch (target_entry.value_ptr.*) {
                .object => |object| object,
                else => return self.fail("an artifact target must contain an object of named artifacts"),
            };
            if (entries.count() == 0) return self.fail("an artifact target must contain at least one artifact");
            var artifact_iterator = entries.iterator();
            while (artifact_iterator.next()) |artifact_entry| {
                if (!Modules.validName(artifact_entry.key_ptr.*)) return self.fail("invalid artifact name");
                const artifact = switch (artifact_entry.value_ptr.*) {
                    .object => |object| object,
                    else => return self.fail("an artifact declaration must be an object"),
                };
                const path = switch (artifact.get("path") orelse return self.fail("an artifact requires path and sha256")) {
                    .string => |text| text,
                    else => return self.fail("artifact path must be a string"),
                };
                if (!validRelativePath(path)) return self.fail("artifact path must stay inside its package");
                const sha256 = switch (artifact.get("sha256") orelse return self.fail("an artifact requires path and sha256")) {
                    .string => |text| text,
                    else => return self.fail("artifact sha256 must be a lowercase hexadecimal digest"),
                };
                if (!validSha256(sha256)) return self.fail("artifact sha256 must be a lowercase hexadecimal digest");
                try artifacts.append(self.allocator, .{
                    .target = target_entry.key_ptr.*,
                    .name = artifact_entry.key_ptr.*,
                    .path = path,
                    .sha256 = sha256,
                });
            }
        }
        std.mem.sort(ManifestArtifact, artifacts.items, {}, manifestArtifactLessThan);
        return artifacts.toOwnedSlice(self.allocator);
    }

    fn findWorkspaceLinksRoot(self: *Resolver, project_root: []const u8) !?[]const u8 {
        const user_root = try self.userLinksRoot();
        var directory = project_root;
        while (true) {
            const candidate = try std.fs.path.join(self.allocator, &.{ directory, ".silex", "links" });
            if ((user_root == null or !std.mem.eql(u8, candidate, user_root.?)) and try exists(self.io, candidate)) {
                return candidate;
            }
            const next = workspaceParentDirectory(directory) orelse break;
            if (std.mem.eql(u8, next, directory)) break;
            directory = next;
        }
        return null;
    }

    fn userLinksRoot(self: *Resolver) !?[]const u8 {
        const global_root = self.global_root orelse return null;
        const silex_root = std.fs.path.dirname(global_root) orelse return null;
        const links_root: []const u8 = try std.fs.path.join(self.allocator, &.{ silex_root, "links" });
        return links_root;
    }

    fn userPackageAllowed(self: *Resolver, name: []const u8) bool {
        const allowlist = self.user_package_allowlist orelse return true;
        var names = std.mem.splitScalar(u8, allowlist, ',');
        while (names.next()) |allowed| {
            if (std.mem.eql(u8, std.mem.trim(u8, allowed, " \t"), name)) return true;
        }
        return false;
    }

    fn resolveImplicitGlobals(self: *Resolver) !void {
        const global_root = self.global_root orelse return;
        var directory = Io.Dir.cwd().openDir(self.io, global_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => |other| return other,
        };
        defer directory.close(self.io);

        var names: std.ArrayList([]const u8) = .empty;
        var iterator = directory.iterateAssumeFirstIteration();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const separator = std.mem.lastIndexOfScalar(u8, entry.name, '@') orelse continue;
            const name = entry.name[0..separator];
            if (!Modules.validName(name) or separator + 1 == entry.name.len) continue;
            if (!self.userPackageAllowed(name)) continue;
            _ = Version.parse(entry.name[separator + 1 ..]) catch continue;
            try names.append(self.allocator, try self.allocator.dupe(u8, name));
        }
        std.mem.sort([]const u8, names.items, {}, stringLessThan);

        var previous: ?[]const u8 = null;
        for (names.items) |name| {
            if (previous) |seen| if (std.mem.eql(u8, seen, name)) continue;
            previous = name;
            if (self.rootDependsOn(name)) continue;

            const index = if (self.find(name)) |existing|
                existing
            else if (try self.bestImplicitGlobal(name)) |selected|
                try self.resolveSelected(selected.root, selected.manifest, name, selected.version, selected.origin)
            else
                continue;
            try self.appendImplicitRootDependency(name, index);
        }
    }

    fn resolveImplicitLinksAt(self: *Resolver, links_root: []const u8, origin: Origin) !void {
        var directory = Io.Dir.cwd().openDir(self.io, links_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => |other| return other,
        };
        defer directory.close(self.io);

        var names: std.ArrayList([]const u8) = .empty;
        var iterator = directory.iterateAssumeFirstIteration();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = entry.name[0 .. entry.name.len - ".json".len];
            if (!Modules.validName(name)) continue;
            if (origin == .user_link and !self.userPackageAllowed(name)) continue;
            try names.append(self.allocator, try self.allocator.dupe(u8, name));
        }
        std.mem.sort([]const u8, names.items, {}, stringLessThan);
        for (names.items) |name| {
            if (self.rootDependsOn(name)) continue;
            const index = if (self.find(name)) |existing|
                existing
            else if (try self.implicitLinkedNamedAt(links_root, name, origin)) |selected|
                try self.resolveSelected(selected.root, selected.manifest, name, selected.version, selected.origin)
            else
                continue;
            try self.appendImplicitRootDependency(name, index);
        }
    }

    fn rootDependsOn(self: *Resolver, name: []const u8) bool {
        for (self.builders.items[0].dependencies.items) |dependency| {
            if (std.mem.eql(u8, dependency.name, name)) return true;
        }
        return false;
    }

    fn appendImplicitRootDependency(self: *Resolver, name: []const u8, package: usize) !void {
        const version = self.builders.items[package].package.version.?;
        try self.builders.items[0].dependencies.append(self.allocator, .{
            .name = name,
            .package = package,
            .constraint = .{ .kind = .exact, .version = version },
        });
    }

    fn resolveDependencies(
        self: *Resolver,
        owner: usize,
        dependencies: []const ManifestDependency,
        development: bool,
    ) anyerror!void {
        for (dependencies) |request| {
            const package = if (development and owner == 0)
                try self.resolveRootDevelopmentRequest(request)
            else
                try self.resolveRequest(owner, request);
            try self.builders.items[owner].dependencies.append(self.allocator, .{
                .name = request.name,
                .package = package,
                .constraint = request.constraint,
            });
        }
    }

    fn resolveRootDevelopmentRequest(self: *Resolver, request: ManifestDependency) anyerror!usize {
        self.resolving_root_dev_dependency = true;
        defer self.resolving_root_dev_dependency = false;
        return self.resolveRequest(0, request) catch |err| switch (err) {
            error.InvalidPackageGraph => if (self.find(request.name) == null)
                return self.fail(try std.fmt.allocPrint(
                    self.allocator,
                    "'{s}' is a development dependency of '{s}'. Run: silex install {s} --dev",
                    .{ request.name, try self.ownerLabel(0), self.builders.items[0].package.name orelse "." },
                ))
            else
                return err,
            else => |other| return other,
        };
    }

    fn resolveRequest(self: *Resolver, owner: usize, request: ManifestDependency) anyerror!usize {
        if (self.find(request.name)) |existing| {
            const builder = &self.builders.items[existing];
            if (!request.constraint.accepts(builder.package.version.?)) {
                return self.fail(try self.selectedVersionDiagnostic(owner, request, builder.package.version.?));
            }
            if (builder.state == .visiting) {
                if (existing == 0 and owner != 0 and self.resolving_root_dev_dependency) return existing;
                return self.fail("package dependency cycle");
            }
            return existing;
        }

        var available: ?Version = null;
        if (try self.linked(owner, request)) |selected| {
            return self.resolveSelected(selected.root, selected.manifest, request.name, selected.version, selected.origin);
        }

        if (try self.bestGlobal(request, &available)) |selected| {
            return self.resolveSelected(selected.root, selected.manifest, request.name, selected.version, selected.origin);
        }
        return self.fail(try self.unresolvedDependencyDiagnostic(owner, request, available));
    }

    const Selected = struct {
        root: []const u8,
        manifest: ParsedManifest,
        version: Version,
        origin: Origin,
    };

    const Link = struct {
        path: []const u8,
    };

    fn linked(self: *Resolver, owner: usize, request: ManifestDependency) !?Selected {
        const selected = try self.linkedNamed(request.name) orelse return null;
        if (!request.constraint.accepts(selected.version)) {
            return self.fail(try self.unresolvedDependencyDiagnostic(owner, request, selected.version));
        }
        return selected;
    }

    fn linkedNamed(self: *Resolver, name: []const u8) !?Selected {
        if (self.workspace_links_root) |root| {
            if (try self.linkedNamedAt(root, name, .workspace_link)) |selected| return selected;
        }
        if (!self.userPackageAllowed(name)) return null;
        const root = try self.userLinksRoot() orelse return null;
        return self.linkedNamedAt(root, name, .user_link);
    }

    fn linkedNamedAt(self: *Resolver, links_root: []const u8, name: []const u8, origin: Origin) !?Selected {
        const file_name = try std.fmt.allocPrint(self.allocator, "{s}.json", .{name});
        const link_path = try std.fs.path.join(self.allocator, &.{ links_root, file_name });
        const source = Io.Dir.cwd().readFileAlloc(self.io, link_path, self.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return self.fail(try std.fmt.allocPrint(
                self.allocator,
                "linked package '{s}' cannot be read; remove or refresh the link in its scope",
                .{name},
            )),
        };
        const link = std.json.parseFromSliceLeaky(Link, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch return self.fail(try std.fmt.allocPrint(
            self.allocator,
            "linked package '{s}' has an invalid link; remove or refresh the link in its scope",
            .{name},
        ));
        const manifest = self.loadRequired(link.path) catch |err| switch (err) {
            error.InvalidPackageGraph => return self.fail(try std.fmt.allocPrint(
                self.allocator,
                "linked package '{s}' is unavailable at '{s}'; remove or refresh the link in its scope",
                .{ name, link.path },
            )),
            else => |other| return other,
        };
        const version = try self.validateSelected(manifest, name, link.path, origin == .user_link);
        try self.validateToolchain(manifest);
        return .{ .root = link.path, .manifest = manifest, .version = version, .origin = origin };
    }

    fn implicitLinkedNamedAt(self: *Resolver, links_root: []const u8, name: []const u8, origin: Origin) !?Selected {
        return self.linkedNamedAt(links_root, name, origin) catch |err| switch (err) {
            error.InvalidPackageGraph => {
                self.diagnostic = null;
                return null;
            },
            else => |other| return other,
        };
    }

    fn bestGlobal(self: *Resolver, request: ManifestDependency, available: *?Version) !?Selected {
        if (!self.userPackageAllowed(request.name)) return null;
        const locked = self.lockedPackage(request.name);
        if (self.project_lock != null and locked == null) return self.fail(try std.fmt.allocPrint(
            self.allocator, "package '{s}' is absent from Silex.lock.json; reinstall from the project", .{request.name}));
        const locked_version = if (locked) |item| Version.parse(item.version) catch unreachable else null;
        var requested_version: ?Version = null;
        if (self.explicit_pin) |pin| {
            if (std.mem.eql(u8, pin.name, request.name)) requested_version = Version.parse(pin.version) catch unreachable;
        }
        const global_root = self.global_root orelse return null;
        var directory = Io.Dir.cwd().openDir(self.io, global_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |other| return other,
        };
        defer directory.close(self.io);
        const prefix = try std.fmt.allocPrint(self.allocator, "{s}@", .{request.name});
        var best: ?Selected = null;
        var toolchain_incompatible: ?Selected = null;
        var iterator = directory.iterateAssumeFirstIteration();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, prefix)) continue;
            const suffix = entry.name[prefix.len..];
            const folder_version = Version.parse(suffix) catch return self.fail("global package folder has an invalid version");
            if (locked_version) |pinned| if (!folder_version.eql(pinned)) continue;
            if (requested_version) |pinned| if (!folder_version.eql(pinned)) continue;
            const root = try std.fs.path.join(self.allocator, &.{ global_root, entry.name });
            var manifest = try self.loadRequired(root);
            const version = try self.validateSelected(manifest, request.name, root, true);
            manifest = try self.trustGlobalPolicy(root, manifest, request.name, version);
            if (locked) |item| {
                const inspected = try self.inspectPackage(root);
                if (inspected.artifacts.len != item.artifacts.len) return self.fail("Silex.lock.json has an inconsistent artifact inventory");
                for (inspected.artifacts, item.artifacts) |actual, expected| {
                    if (!std.mem.eql(u8, actual.target, expected.target) or !std.mem.eql(u8, actual.name, expected.name) or
                        !std.mem.eql(u8, actual.path, expected.path) or !std.mem.eql(u8, actual.sha256, expected.sha256))
                        return self.fail("Silex.lock.json has an inconsistent artifact inventory");
                }
                const receipt_path = try std.fs.path.join(self.allocator, &.{ root, ".silex", "source.json" });
                const receipt_source = Io.Dir.cwd().readFileAlloc(self.io, receipt_path, self.allocator, .limited(1024 * 1024)) catch
                    return self.fail("locked package source proof cannot be read");
                const receipt = std.json.parseFromSliceLeaky(struct {
                    schema: u8,
                    publication_sha256: []const u8,
                    source_sha256: []const u8,
                    manifest_sha256: []const u8,
                    dependencies: []const LockedDependency,
                }, self.allocator, receipt_source, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch
                    return self.fail("locked package source proof is invalid");
                if (receipt.schema != 4 or !std.mem.eql(u8, receipt.publication_sha256, item.publication_sha256) or
                    !std.mem.eql(u8, receipt.source_sha256, item.source_sha256) or
                    !std.mem.eql(u8, receipt.manifest_sha256, item.manifest_sha256) or
                    receipt.dependencies.len != item.dependencies.len)
                    return self.fail("installed package does not match Silex.lock.json");
                for (receipt.dependencies, item.dependencies) |actual, expected| {
                    if (!std.mem.eql(u8, actual.name, expected.name) or
                        !std.mem.eql(u8, actual.version, expected.version))
                        return self.fail("installed package dependencies do not match Silex.lock.json");
                }
            }
            if (!folder_version.eql(version)) return self.fail("global package folder and manifest version differ");
            available.* = newest(available.*, version);
            if (!request.constraint.accepts(version)) continue;
            if (!manifest.silex_requirement.?.accepts(self.toolchain_version)) {
                if (toolchain_incompatible == null or version.order(toolchain_incompatible.?.version) == .gt) {
                    toolchain_incompatible = .{ .root = root, .manifest = manifest, .version = version, .origin = .installed };
                }
                continue;
            }
            if (best == null or version.order(best.?.version) == .gt) {
                best = .{ .root = root, .manifest = manifest, .version = version, .origin = .installed };
            }
        }
        if (best == null) {
            if (locked != null) return self.fail("locked package version is not installed; reinstall from the project");
            if (toolchain_incompatible) |selected| try self.validateToolchain(selected.manifest);
        }
        return best;
    }

    fn bestImplicitGlobal(self: *Resolver, name: []const u8) !?Selected {
        if (!self.userPackageAllowed(name)) return null;
        const global_root = self.global_root orelse return null;
        var directory = Io.Dir.cwd().openDir(self.io, global_root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |other| return other,
        };
        defer directory.close(self.io);
        const prefix = try std.fmt.allocPrint(self.allocator, "{s}@", .{name});
        var best: ?Selected = null;
        var iterator = directory.iterateAssumeFirstIteration();
        while (try iterator.next(self.io)) |entry| {
            if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, prefix)) continue;
            const folder_version = Version.parse(entry.name[prefix.len..]) catch continue;
            const root = try std.fs.path.join(self.allocator, &.{ global_root, entry.name });
            var manifest = try self.loadRequired(root);
            const version = try self.validateSelected(manifest, name, root, true);
            manifest = try self.trustGlobalPolicy(root, manifest, name, version);
            if (!folder_version.eql(version)) return self.fail("global package folder and manifest version differ");
            if (!manifest.silex_requirement.?.accepts(self.toolchain_version)) continue;
            if (best == null or version.order(best.?.version) == .gt) {
                best = .{ .root = root, .manifest = manifest, .version = version, .origin = .installed };
            }
        }
        return best;
    }

    fn trustGlobalPolicy(
        self: *Resolver,
        root: []const u8,
        manifest: ParsedManifest,
        name: []const u8,
        version: Version,
    ) !ParsedManifest {
        var trusted = manifest;
        trusted.extensions = &.{};
        trusted.catalogs = &.{};
        const receipt_path = try std.fs.path.join(self.allocator, &.{ root, ".silex", "source.json" });
        const source = Io.Dir.cwd().readFileAlloc(self.io, receipt_path, self.allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return trusted,
            else => return self.fail("installed package source proof cannot be read"),
        };
        const GitReceipt = struct {
            schema: u8,
            name: []const u8,
            version: []const u8,
            repository: []const u8,
            commit: []const u8,
            archive_sha256: []const u8,
            manifest_sha256: []const u8,
            extensions: []const ExtensionPolicy,
            catalogs: []const []const u8 = &.{},
        };
        const RegistryReceipt = struct {
            schema: u8,
            name: []const u8,
            version: []const u8,
            origin: []const u8,
            publication_sha256: []const u8,
            source_sha256: []const u8,
            manifest_sha256: []const u8,
            dependencies: []const LockedDependency,
            artifacts: []const ManifestArtifact,
            extensions: []const ExtensionPolicy,
            catalogs: []const []const u8 = &.{},
        };
        const header = std.json.parseFromSliceLeaky(struct { schema: u8 }, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch return self.fail("installed package has an invalid source proof; remove it and reinstall");
        const version_text = try std.fmt.allocPrint(
            self.allocator,
            "{d}.{d}.{d}",
            .{ version.major, version.minor, version.patch },
        );
        const manifest_path = try std.fs.path.join(self.allocator, &.{ root, "Package.json" });
        const manifest_sha256 = try fileSha256(self.allocator, self.io, manifest_path);
        var receipt_extensions: []const ExtensionPolicy = &.{};
        var receipt_catalogs: []const []const u8 = &.{};
        switch (header.schema) {
            3 => {
                const receipt = std.json.parseFromSliceLeaky(GitReceipt, self.allocator, source, .{
                    .allocate = .alloc_always,
                    .ignore_unknown_fields = false,
                }) catch return self.fail("installed package has an invalid source proof; remove it and reinstall");
                if (!std.mem.eql(u8, receipt.name, name) or
                    !std.mem.eql(u8, receipt.version, version_text) or
                    receipt.repository.len == 0 or
                    !validObjectId(receipt.commit) or
                    !validSha256(receipt.archive_sha256) or
                    !std.mem.eql(u8, receipt.manifest_sha256, manifest_sha256) or
                    !equalExtensionPolicies(receipt.extensions, manifest.extensions) or
                    !equalStrings(receipt.catalogs, manifest.catalogs))
                {
                    return self.fail("installed package does not match its source proof; remove it and reinstall");
                }
                receipt_extensions = receipt.extensions;
                receipt_catalogs = receipt.catalogs;
            },
            4 => {
                const receipt = std.json.parseFromSliceLeaky(RegistryReceipt, self.allocator, source, .{
                    .allocate = .alloc_always,
                    .ignore_unknown_fields = false,
                }) catch return self.fail("installed package has an invalid source proof; remove it and reinstall");
                if (!std.mem.eql(u8, receipt.name, name) or
                    !std.mem.eql(u8, receipt.version, version_text) or
                    !validRegistryOrigin(receipt.origin) or
                    !validSha256(receipt.publication_sha256) or
                    !validSha256(receipt.source_sha256) or
                    !std.mem.eql(u8, receipt.manifest_sha256, manifest_sha256) or
                    !equalExtensionPolicies(receipt.extensions, manifest.extensions) or
                    !equalStrings(receipt.catalogs, manifest.catalogs))
                {
                    return self.fail("installed package does not match its source proof; remove it and reinstall");
                }
                if (receipt.dependencies.len != manifest.dependencies.len) return self.fail("installed package has inconsistent dependency proof");
                for (receipt.dependencies, manifest.dependencies) |selected, declared| {
                    const selected_version = Version.parse(selected.version) catch return self.fail("installed package has invalid dependency proof");
                    if (!std.mem.eql(u8, selected.name, declared.name) or !declared.constraint.accepts(selected_version))
                        return self.fail("installed package has inconsistent dependency proof");
                }
                const declared_artifacts = (try self.inspectPackage(root)).artifacts;
                for (receipt.artifacts) |acquired| {
                    var found = false;
                    for (declared_artifacts) |item| {
                        if (std.mem.eql(u8, acquired.target, item.target) and
                            std.mem.eql(u8, acquired.name, item.name) and
                            std.mem.eql(u8, acquired.path, item.path) and
                            std.mem.eql(u8, acquired.sha256, item.sha256)) found = true;
                    }
                    if (!found) return self.fail("installed package has inconsistent artifact proof");
                }
                receipt_extensions = receipt.extensions;
                receipt_catalogs = receipt.catalogs;
            },
            else => return self.fail("installed package has an invalid source proof; remove it and reinstall"),
        }
        trusted.extensions = receipt_extensions;
        trusted.catalogs = receipt_catalogs;
        return trusted;
    }

    fn selectedVersionDiagnostic(self: *Resolver, owner: usize, request: ManifestDependency, selected: Version) ![]const u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "package '{s}' requires '{s}' {c}{d}.{d}.{d}, but version {d}.{d}.{d} is already selected",
            .{
                try self.ownerLabel(owner),
                request.name,
                constraintSymbol(request.constraint),
                request.constraint.version.major,
                request.constraint.version.minor,
                request.constraint.version.patch,
                selected.major,
                selected.minor,
                selected.patch,
            },
        );
    }

    fn unresolvedDependencyDiagnostic(
        self: *Resolver,
        owner: usize,
        request: ManifestDependency,
        available: ?Version,
    ) ![]const u8 {
        const owner_label = try self.ownerLabel(owner);
        if (available) |version| return std.fmt.allocPrint(
            self.allocator,
            "package '{s}' requires '{s}' {c}{d}.{d}.{d}, but available version {d}.{d}.{d} is incompatible",
            .{
                owner_label,
                request.name,
                constraintSymbol(request.constraint),
                request.constraint.version.major,
                request.constraint.version.minor,
                request.constraint.version.patch,
                version.major,
                version.minor,
                version.patch,
            },
        );
        return std.fmt.allocPrint(
            self.allocator,
            "package '{s}' requires '{s}' {c}{d}.{d}.{d}, but no package named '{s}' is available",
            .{
                owner_label,
                request.name,
                constraintSymbol(request.constraint),
                request.constraint.version.major,
                request.constraint.version.minor,
                request.constraint.version.patch,
                request.name,
            },
        );
    }

    fn ownerLabel(self: *Resolver, owner: usize) ![]const u8 {
        const package = self.builders.items[owner].package;
        const name = package.name orelse return "application";
        const version = package.version orelse return name;
        return std.fmt.allocPrint(self.allocator, "{s}@{d}.{d}.{d}", .{ name, version.major, version.minor, version.patch });
    }

    fn resolveSelected(
        self: *Resolver,
        root: []const u8,
        manifest: ParsedManifest,
        name: []const u8,
        version: Version,
        origin: Origin,
    ) anyerror!usize {
        if (self.find(name)) |existing| return existing;
        try self.validateToolchain(manifest);
        const roots = try self.moduleRoots(root, manifest.sources);
        const index = self.builders.items.len;
        try self.builders.append(self.allocator, .{
            .package = .{
                .name = name,
                .version = version,
                .origin = origin,
                .extensions = manifest.extensions,
                .catalogs = manifest.catalogs,
                .root = root,
                .module_roots = roots.active,
                .inactive_modules = roots.inactive,
                .dependencies = &.{},
                .boundary_providers = manifest.boundary_providers,
            },
            .state = .visiting,
        });
        try self.resolveDependencies(index, manifest.dependencies, false);
        self.builders.items[index].state = .done;
        return index;
    }

    const ModuleRoots = struct {
        active: []const ModuleRoot,
        inactive: []const []const u8,
    };

    fn moduleRoots(self: *Resolver, root: []const u8, sources: ?[]const u8) !ModuleRoots {
        const source_directory = sources orelse return .{
            .active = try self.allocator.dupe(ModuleRoot, &.{.{ .path = root, .origin = .portable }}),
            .inactive = &.{},
        };

        var active: std.ArrayList(ModuleRoot) = .empty;
        try active.append(self.allocator, .{
            .path = try sourceRootPath(self.allocator, root, source_directory),
            .origin = .portable,
        });
        var names: std.ArrayList([]const u8) = .empty;
        try self.collectVariants(root, "Platform", self.target.platform.directoryName(), source_directory, .platform, &active, &names);
        try self.collectVariants(root, "Target", self.target.name(), source_directory, .target, &active, &names);
        std.mem.sort([]const u8, names.items, {}, stringLessThan);
        var unique: std.ArrayList([]const u8) = .empty;
        for (names.items) |name| {
            if (unique.items.len == 0 or !std.mem.eql(u8, unique.items[unique.items.len - 1], name)) {
                try unique.append(self.allocator, name);
            }
        }
        return .{ .active = try active.toOwnedSlice(self.allocator), .inactive = try unique.toOwnedSlice(self.allocator) };
    }

    fn collectVariants(
        self: *Resolver,
        root: []const u8,
        category: []const u8,
        selected: []const u8,
        sources: []const u8,
        origin: Modules.Origin,
        active: *std.ArrayList(ModuleRoot),
        names: *std.ArrayList([]const u8),
    ) !void {
        const category_path = try std.fs.path.join(self.allocator, &.{ root, category });
        // Only a missing parent proves there is no selected variant. Even
        // without enumeration rights, probe the exact path as before.
        var directory: ?Io.Dir = Io.Dir.cwd().openDir(self.io, category_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => null,
        };
        defer if (directory) |dir| dir.close(self.io);
        const selected_root = try std.fs.path.join(self.allocator, &.{ category_path, selected });
        const path = try sourceRootPath(self.allocator, selected_root, sources);
        if (try exists(self.io, path)) try active.append(self.allocator, .{ .path = path, .origin = origin });
        var entries = (directory orelse return).iterateAssumeFirstIteration();
        while (entries.next(self.io) catch null) |entry| {
            if (entry.kind != .directory or std.mem.eql(u8, entry.name, selected)) continue;
            const variant_root = try std.fs.path.join(self.allocator, &.{ category_path, entry.name });
            const module_root = try sourceRootPath(self.allocator, variant_root, sources);
            const discovered = Modules.discoverOwned(self.allocator, self.io, module_root, null, 0) catch continue;
            for (discovered.providers) |provider| try names.append(self.allocator, provider.name);
        }
    }

    fn validateSelected(
        self: *Resolver,
        manifest: ParsedManifest,
        expected_name: []const u8,
        root: []const u8,
        global: bool,
    ) !Version {
        _ = root;
        const name = manifest.name orelse return self.fail("a package dependency requires name and version");
        const version = manifest.version orelse return self.fail("a package dependency requires name and version");
        if (!std.mem.eql(u8, name, expected_name)) return self.fail("package folder and manifest name differ");
        if (global and manifest.silex_requirement == null) {
            return self.fail(try std.fmt.allocPrint(
                self.allocator,
                "installed package '{s}@{d}.{d}.{d}' does not declare requires.silex",
                .{ name, version.major, version.minor, version.patch },
            ));
        }
        return version;
    }

    fn validateToolchain(self: *Resolver, manifest: ParsedManifest) !void {
        const requirement = manifest.silex_requirement orelse return;
        if (requirement.accepts(self.toolchain_version)) return;
        const label = if (manifest.name) |name|
            if (manifest.version) |package_version|
                try std.fmt.allocPrint(
                    self.allocator,
                    "{s}@{d}.{d}.{d}",
                    .{ name, package_version.major, package_version.minor, package_version.patch },
                )
            else
                name
        else
            "application";
        return self.fail(try std.fmt.allocPrint(
            self.allocator,
            "package '{s}' requires Silex {s}, but this toolchain is Silex {d}.{d}.{d}",
            .{
                label,
                requirement.text,
                self.toolchain_version.major,
                self.toolchain_version.minor,
                self.toolchain_version.patch,
            },
        ));
    }

    fn validateNamespaceExtensions(self: *Resolver) !void {
        for (self.builders.items) |builder| {
            const child = builder.package.name orelse continue;
            const separator = std.mem.lastIndexOfScalar(u8, child, '.') orelse continue;
            const parent_name = child[0..separator];
            const parent_index = self.find(parent_name) orelse return self.fail(try std.fmt.allocPrint(
                self.allocator,
                "package '{s}' requires parent package '{s}' to authorize its namespace",
                .{ child, parent_name },
            ));
            const parent = self.builders.items[parent_index].package;
            if (extensionPolicy(parent.extensions, child) != null) continue;
            return self.fail(try std.fmt.allocPrint(
                self.allocator,
                "package '{s}' does not authorize package '{s}' as a namespace extension",
                .{ parent_name, child },
            ));
        }
    }

    fn validateBoundaryRequirements(self: *Resolver, graph: Graph) !void {
        for (graph.packages, 0..) |package, owner| {
            for (package.boundary_providers) |provider| {
                for (provider.requires) |requirement| {
                    var direct = std.mem.eql(u8, package.name.?, requirement.package);
                    for (package.dependencies) |dependency| {
                        if (std.mem.eql(u8, dependency.name, requirement.package)) {
                            direct = true;
                            break;
                        }
                    }
                    if (!direct) return self.fail(try std.fmt.allocPrint(
                        self.allocator,
                        "boundary provider '{s}.{s}' requires provider '{s}.{s}' from a package that is not a direct dependency",
                        .{ package.name.?, provider.name, requirement.package, requirement.provider },
                    ));
                    if (graph.requiredBoundaryProvider(owner, requirement) == null) {
                        return self.fail(try std.fmt.allocPrint(
                            self.allocator,
                            "boundary provider '{s}.{s}' requires unavailable provider '{s}.{s}' for target '{s}'",
                            .{ package.name.?, provider.name, requirement.package, requirement.provider, self.target.name() },
                        ));
                    }
                }
            }
        }
    }

    fn validateRootIdentity(self: *Resolver, manifest: ParsedManifest, root: []const u8) !void {
        if ((manifest.name == null) != (manifest.version == null)) {
            return self.fail("a manifest must declare name and version together");
        }
        if (manifest.name) |name| {
            if (!Modules.validName(name)) return self.fail("invalid package identity");
            if (std.mem.eql(u8, try localRootName(self.allocator, self.io, root), name)) return;
            if (try self.matchesInstalledRoot(root, name, manifest.version.?)) return;
            return self.fail("local package folder and manifest name differ");
        }
    }

    fn matchesInstalledRoot(self: *Resolver, root: []const u8, name: []const u8, version: Version) !bool {
        const global_root = self.global_root orelse return false;
        const canonical_root = try Io.Dir.cwd().realPathFileAlloc(self.io, root, self.allocator);
        const canonical_global = try Io.Dir.cwd().realPathFileAlloc(self.io, global_root, self.allocator);
        const parent = std.fs.path.dirname(canonical_root) orelse return false;
        if (!std.mem.eql(u8, parent, canonical_global)) return false;
        const expected = try std.fmt.allocPrint(
            self.allocator,
            "{s}@{d}.{d}.{d}",
            .{ name, version.major, version.minor, version.patch },
        );
        return std.mem.eql(u8, std.fs.path.basename(canonical_root), expected);
    }

    fn loadOptional(self: *Resolver, path: []const u8) !?ParsedManifest {
        if (!try exists(self.io, path)) return null;
        return try self.parseManifest(path);
    }

    fn loadRequired(self: *Resolver, root: []const u8) !ParsedManifest {
        try self.rejectLegacy(root);
        const path = try std.fs.path.join(self.allocator, &.{ root, "Package.json" });
        return self.parseManifest(path);
    }

    fn rejectLegacy(self: *Resolver, root: []const u8) !void {
        const legacy_at = try std.fs.path.join(self.allocator, &.{ root, "@Module.json" });
        const legacy_plain = try std.fs.path.join(self.allocator, &.{ root, "Module.json" });
        if (try exists(self.io, legacy_at) or try exists(self.io, legacy_plain)) {
            return self.fail("legacy package manifests are not supported; use Package.json");
        }
    }

    fn parseManifest(self: *Resolver, path: []const u8) !ParsedManifest {
        const raw = try self.readManifest(path);
        var manifest = try self.parseManifestCore(raw);
        manifest.boundary_providers = try self.parseBoundary(
            raw.boundary,
            raw.artifacts,
            raw.name,
            std.fs.path.dirname(path) orelse ".",
        );
        return manifest;
    }

    fn readManifest(self: *Resolver, path: []const u8) !RawManifest {
        const source = Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1024 * 1024)) catch {
            return self.fail("package manifest cannot be read");
        };
        return std.json.parseFromSliceLeaky(RawManifest, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch return self.fail("invalid package manifest or unsupported field");
    }

    fn parseManifestCore(self: *Resolver, raw: RawManifest) !ParsedManifest {
        if ((raw.name == null) != (raw.version == null)) {
            return self.fail("a manifest must declare name and version together");
        }
        const version = if (raw.version) |text|
            Version.parse(text) catch return self.fail("invalid package version")
        else
            null;
        if (raw.repository) |repository| {
            if (!validDevelopmentRepository(repository)) return self.fail("repository must be a GitHub HTTPS repository URL");
        }
        if (raw.name) |name| {
            if (!Modules.validName(name)) return self.fail("invalid package identity");
            if (reservedContextualRoot(name)) return self.fail("Package and Module are reserved package-name roots");
        }
        const sources = raw.sources orelse "Module";
        if (!validSourceDirectory(sources)) {
            return self.fail("sources must be '.' or a normalized relative directory inside the package");
        }

        const description = if (raw.description) |description|
            try self.parseDescription(description)
        else
            null;

        var authors: std.ArrayList([]const u8) = .empty;
        if (raw.authors) |value| {
            const array = switch (value) {
                .array => |array| array,
                else => return self.fail("authors must be a non-empty array of names"),
            };
            if (array.items.len == 0) return self.fail("authors must be a non-empty array of names");
            for (array.items) |item| {
                const author = switch (item) {
                    .string => |text| text,
                    else => return self.fail("each author must be a name string"),
                };
                if (!validMetadataLine(author)) {
                    return self.fail("each author must be a non-empty single-line string without surrounding whitespace");
                }
                for (authors.items) |existing| {
                    if (std.mem.eql(u8, existing, author)) return self.fail("authors must be unique");
                }
                try authors.append(self.allocator, author);
            }
        }

        if (raw.friends != null) {
            return self.fail("friends moved into extension permissions; set friend inside the matching extensions entry");
        }

        var extensions: std.ArrayList(ExtensionPolicy) = .empty;
        if (raw.extensions) |value| {
            const package_name = raw.name orelse return self.fail("an application manifest cannot declare extensions");
            switch (value) {
                .object => |object| {
                    var iterator = object.iterator();
                    while (iterator.next()) |entry| {
                        const extension = entry.key_ptr.*;
                        if (!validExtensionGrant(package_name, extension)) {
                            return self.fail("an extension grant must name one direct child package or use Parent.*");
                        }
                        const permissions = switch (entry.value_ptr.*) {
                            .object => |permissions| permissions,
                            else => return self.fail("extension permissions must be an object"),
                        };
                        var policy: ExtensionPolicy = .{ .name = extension };
                        var permission_iterator = permissions.iterator();
                        while (permission_iterator.next()) |permission| {
                            const enabled = switch (permission.value_ptr.*) {
                                .bool => |enabled| enabled,
                                else => return self.fail("extension permissions must be boolean"),
                            };
                            if (std.mem.eql(u8, permission.key_ptr.*, "friend")) {
                                policy.friend = enabled;
                            } else if (std.mem.eql(u8, permission.key_ptr.*, "suite")) {
                                policy.suite = enabled;
                            } else if (std.mem.eql(u8, permission.key_ptr.*, "merge")) {
                                policy.merge = enabled;
                            } else {
                                return self.fail("an extension accepts only friend, suite, and merge permissions");
                            }
                        }
                        if (policy.suite and std.mem.endsWith(u8, extension, ".*")) {
                            return self.fail("suite permission requires an exact package name; wildcard extensions cannot be installed deterministically");
                        }
                        if (policy.merge and std.mem.endsWith(u8, extension, ".*")) {
                            return self.fail("merge permission requires an exact package name; wildcard extensions cannot share a module deterministically");
                        }
                        try extensions.append(self.allocator, policy);
                    }
                },
                .array => |array| if (array.items.len != 0) {
                    return self.fail("extensions must be an object mapping direct child package names to permissions");
                },
                else => return self.fail("extensions must be an object mapping direct child package names to permissions"),
            }
            std.mem.sort(ExtensionPolicy, extensions.items, {}, extensionPolicyLessThan);
        }

        var catalogs: std.ArrayList([]const u8) = .empty;
        if (raw.catalogs) |value| {
            const package_name = raw.name orelse return self.fail("an application manifest cannot declare catalogs");
            const array = switch (value) {
                .array => |array| array,
                else => return self.fail("catalogs must be an array of umbrella module names"),
            };
            for (array.items) |item| {
                const catalog = switch (item) {
                    .string => |text| text,
                    else => return self.fail("a catalog must be a module name string"),
                };
                if (!Modules.validName(catalog) or !belongsTo(catalog, package_name)) {
                    return self.fail("a catalog must name an umbrella module owned by the package");
                }
                try catalogs.append(self.allocator, catalog);
            }
            std.mem.sort([]const u8, catalogs.items, {}, stringLessThan);
            if (catalogs.items.len > 1) {
                for (catalogs.items[1..], catalogs.items[0 .. catalogs.items.len - 1]) |current, previous| {
                    if (std.mem.eql(u8, current, previous)) return self.fail("catalogs must be unique");
                }
            }
        }

        var silex_requirement: ?SilexRequirement = null;
        if (raw.requires) |value| {
            const object = switch (value) {
                .object => |object| object,
                else => return self.fail("requires must be an object containing silex"),
            };
            if (object.count() != 1 or object.get("silex") == null) {
                return self.fail("requires accepts only a silex version range");
            }
            const text = switch (object.get("silex").?) {
                .string => |text| text,
                else => return self.fail("requires.silex must be a version range string"),
            };
            silex_requirement = SilexRequirement.parse(text) catch
                return self.fail("invalid requires.silex version range; expected '>=MAJOR.MINOR.PATCH' with optional '<MAJOR.MINOR.PATCH'");
        }

        const dependencies = try self.parseDependencies(raw.dependencies, "dependencies");
        const dev_dependencies = try self.parseDependencies(raw.devDependencies, "devDependencies");
        for (dev_dependencies) |development| {
            for (dependencies) |dependency| {
                if (std.mem.eql(u8, development.name, dependency.name)) {
                    return self.fail("a package cannot appear in both dependencies and devDependencies");
                }
            }
        }
        return .{
            .name = raw.name,
            .version = version,
            .repository = raw.repository,
            .sources = sources,
            .description = description,
            .authors = try authors.toOwnedSlice(self.allocator),
            .extensions = try extensions.toOwnedSlice(self.allocator),
            .catalogs = try catalogs.toOwnedSlice(self.allocator),
            .silex_requirement = silex_requirement,
            .dependencies = dependencies,
            .dev_dependencies = dev_dependencies,
            .boundary_providers = &.{},
        };
    }

    fn parseDescription(self: *Resolver, value: std.json.Value) !ManifestDescription {
        return switch (value) {
            .string => |text| description: {
                if (!validMetadataLine(text)) {
                    return self.fail("description must be a non-empty single-line string without surrounding whitespace");
                }
                break :description .{ .plain = text };
            },
            .object => |object| description: {
                if (object.count() == 0) {
                    return self.fail("localized description must contain at least the 'en' translation");
                }
                var translations: std.ArrayList(ManifestDescription.Translation) = .empty;
                var iterator = object.iterator();
                var has_english = false;
                while (iterator.next()) |entry| {
                    const language = entry.key_ptr.*;
                    if (!validLanguageTag(language)) {
                        return self.fail("description language keys must be valid language tags");
                    }
                    for (translations.items) |translation| {
                        if (std.ascii.eqlIgnoreCase(translation.language, language)) {
                            return self.fail("description language keys must be unique ignoring case");
                        }
                    }
                    const text = switch (entry.value_ptr.*) {
                        .string => |text| text,
                        else => return self.fail("each localized description must be a string"),
                    };
                    if (!validMetadataLine(text)) {
                        return self.fail("each localized description must be a non-empty single-line string without surrounding whitespace");
                    }
                    has_english = has_english or std.ascii.eqlIgnoreCase(language, "en");
                    try translations.append(self.allocator, .{ .language = language, .text = text });
                }
                if (!has_english) {
                    return self.fail("localized description must contain at least the 'en' translation");
                }
                std.mem.sort(ManifestDescription.Translation, translations.items, {}, translationLessThan);
                break :description .{ .localized = try translations.toOwnedSlice(self.allocator) };
            },
            else => self.fail("description must be a string or an object of localized descriptions"),
        };
    }

    fn parseDependencies(
        self: *Resolver,
        value: ?std.json.Value,
        field: []const u8,
    ) ![]const ManifestDependency {
        var dependencies: std.ArrayList(ManifestDependency) = .empty;
        if (value) |present| {
            const object = switch (present) {
                .object => |object| object,
                else => return self.fail(try std.fmt.allocPrint(
                    self.allocator,
                    "{s} must be an object of version constraints",
                    .{field},
                )),
            };
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const name = entry.key_ptr.*;
                if (!Modules.validName(name)) return self.fail("invalid dependency identity");
                if (reservedContextualRoot(name)) return self.fail("Package and Module are reserved package-name roots");
                const text = switch (entry.value_ptr.*) {
                    .string => |text| text,
                    else => return self.fail("a dependency value must be a version constraint string"),
                };
                try dependencies.append(self.allocator, .{
                    .name = name,
                    .constraint = Constraint.parse(text) catch return self.fail("invalid dependency version constraint"),
                });
            }
            std.mem.sort(ManifestDependency, dependencies.items, {}, dependencyLessThan);
        }
        return dependencies.toOwnedSlice(self.allocator);
    }

    fn parseBoundary(
        self: *Resolver,
        value: ?std.json.Value,
        artifacts: ?std.json.Value,
        package_name: ?[]const u8,
        root: []const u8,
    ) ![]const BoundaryProvider {
        const boundary_value = value orelse return &.{};
        if (package_name == null) return self.fail("an application manifest cannot declare a native boundary");
        const targets = switch (boundary_value) {
            .object => |object| object,
            else => return self.fail("boundary must be an object keyed by target"),
        };
        const selected = targets.get(self.target.name()) orelse return &.{};
        const target_object = switch (selected) {
            .object => |object| object,
            else => return self.fail("a boundary target must be an object"),
        };
        if (target_object.count() != 1 or target_object.get("providers") == null) {
            return self.fail("a boundary target accepts only providers");
        }
        const providers_object = switch (target_object.get("providers").?) {
            .object => |object| object,
            else => return self.fail("boundary providers must be an object"),
        };
        var providers: std.ArrayList(BoundaryProvider) = .empty;
        var iterator = providers_object.iterator();
        while (iterator.next()) |entry| {
            const provider_name = entry.key_ptr.*;
            if (!Modules.validName(provider_name) or std.mem.indexOfScalar(u8, provider_name, '.') != null) {
                return self.fail("invalid boundary provider name");
            }
            const provider = switch (entry.value_ptr.*) {
                .object => |object| object,
                else => return self.fail("a boundary provider must be an object"),
            };
            if (provider.count() == 0 or provider.count() > 4) {
                return self.fail("a boundary provider requires archive, frameworks, libraries, or another provider");
            }
            var field_iterator = provider.iterator();
            while (field_iterator.next()) |field| {
                if (!std.mem.eql(u8, field.key_ptr.*, "archive") and
                    !std.mem.eql(u8, field.key_ptr.*, "frameworks") and
                    !std.mem.eql(u8, field.key_ptr.*, "libraries") and
                    !std.mem.eql(u8, field.key_ptr.*, "requires"))
                {
                    return self.fail("unsupported boundary provider field");
                }
            }
            var relative_archive: ?[]const u8 = null;
            var archive: ?[]const u8 = null;
            if (provider.get("archive")) |archive_value| {
                relative_archive = switch (archive_value) {
                    .string => |path| path,
                    else => return self.fail("boundary archive must be a relative path string"),
                };
                if (!validRelativePath(relative_archive.?)) return self.fail("boundary archive must stay inside its package");
                archive = try std.fs.path.join(self.allocator, &.{ root, relative_archive.? });
                if (!try exists(self.io, archive.?)) {
                    return self.fail("boundary archive is missing; run 'silex install <package-directory>'");
                }
                if (!validArchive(self.io, archive.?, self.target)) return self.fail("boundary archive does not match its target");
            }
            var frameworks: std.ArrayList([]const u8) = .empty;
            if (provider.get("frameworks")) |framework_value| {
                const array = switch (framework_value) {
                    .array => |array| array,
                    else => return self.fail("boundary frameworks must be an array of names"),
                };
                for (array.items) |item| {
                    const framework = switch (item) {
                        .string => |name| name,
                        else => return self.fail("boundary frameworks must contain names"),
                    };
                    if (!Modules.validName(framework) or std.mem.indexOfScalar(u8, framework, '.') != null) {
                        return self.fail("invalid boundary framework name");
                    }
                    for (frameworks.items) |existing| if (std.mem.eql(u8, existing, framework)) {
                        return self.fail("duplicate boundary framework");
                    };
                    try frameworks.append(self.allocator, framework);
                }
                std.mem.sort([]const u8, frameworks.items, {}, stringLessThan);
            }
            if (frameworks.items.len != 0 and self.target.platform != .macos) {
                return self.fail("boundary frameworks are available only on macOS");
            }
            var libraries: std.ArrayList([]const u8) = .empty;
            if (provider.get("libraries")) |library_value| {
                const array = switch (library_value) {
                    .array => |array| array,
                    else => return self.fail("boundary libraries must be an array of names"),
                };
                for (array.items) |item| {
                    const library = switch (item) {
                        .string => |name| name,
                        else => return self.fail("boundary libraries must contain names"),
                    };
                    if (!validLibraryName(library)) return self.fail("invalid boundary library name");
                    for (libraries.items) |existing| if (std.mem.eql(u8, existing, library)) {
                        return self.fail("duplicate boundary library");
                    };
                    try libraries.append(self.allocator, library);
                }
                std.mem.sort([]const u8, libraries.items, {}, stringLessThan);
            }
            var requirements: std.ArrayList(BoundaryProviderRequirement) = .empty;
            if (provider.get("requires")) |requires_value| {
                const array = switch (requires_value) {
                    .array => |array| array,
                    else => return self.fail("boundary provider requires must be an array of qualified provider names"),
                };
                for (array.items) |item| {
                    const qualified = switch (item) {
                        .string => |name| name,
                        else => return self.fail("boundary provider requires must contain qualified provider names"),
                    };
                    const separator = std.mem.lastIndexOfScalar(u8, qualified, '.') orelse
                        return self.fail("a required boundary provider must be qualified by its package name");
                    const package = qualified[0..separator];
                    const required_provider = qualified[separator + 1 ..];
                    if (!Modules.validName(package) or
                        !Modules.validName(required_provider) or
                        std.mem.indexOfScalar(u8, required_provider, '.') != null)
                    {
                        return self.fail("invalid required boundary provider name");
                    }
                    for (requirements.items) |existing| {
                        if (std.mem.eql(u8, existing.package, package) and
                            std.mem.eql(u8, existing.provider, required_provider))
                        {
                            return self.fail("duplicate required boundary provider");
                        }
                    }
                    try requirements.append(self.allocator, .{ .package = package, .provider = required_provider });
                }
            }
            if (archive == null and frameworks.items.len == 0 and libraries.items.len == 0 and requirements.items.len == 0) {
                return self.fail("a boundary provider requires archive, frameworks, libraries, or another provider");
            }
            try providers.append(self.allocator, .{
                .name = provider_name,
                .archive = archive,
                .artifact_sha256 = if (relative_archive) |path| artifactSha256(artifacts, self.target.name(), path) orelse "" else "",
                .frameworks = try frameworks.toOwnedSlice(self.allocator),
                .libraries = try libraries.toOwnedSlice(self.allocator),
                .requires = try requirements.toOwnedSlice(self.allocator),
            });
        }
        std.mem.sort(BoundaryProvider, providers.items, {}, boundaryProviderLessThan);
        return providers.toOwnedSlice(self.allocator);
    }

    fn find(self: Resolver, name: []const u8) ?usize {
        for (self.builders.items, 0..) |builder, index| {
            if (builder.package.name) |candidate| if (std.mem.eql(u8, candidate, name)) return index;
        }
        return null;
    }

    fn fail(self: *Resolver, message: []const u8) error{InvalidPackageGraph} {
        self.diagnostic = message;
        return error.InvalidPackageGraph;
    }
};

fn localRootName(allocator: Allocator, io: Io, root: []const u8) ![]const u8 {
    const basename = std.fs.path.basename(root);
    if (!std.mem.eql(u8, basename, ".") and !std.mem.eql(u8, basename, "..")) return basename;
    const canonical = try Io.Dir.cwd().realPathFileAlloc(io, root, allocator);
    return std.fs.path.basename(canonical);
}

test "resolve the current directory name for local package identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const canonical = try Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", arena.allocator());
    try std.testing.expectEqualStrings(
        std.fs.path.basename(canonical),
        try localRootName(arena.allocator(), std.testing.io, "."),
    );
}

test "resolve a versioned installed package as the project root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Global/GFX@0.37.0/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/GFX@0.37.0/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"0.37.0\",\"requires\":{\"silex\":\">=0.38.0\"}}",
    });
    const global = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Global" });
    const root = try std.fs.path.join(allocator, &.{ global, "GFX@0.37.0" });
    var resolver = Resolver.init(allocator, std.testing.io, global);
    const graph = try resolver.resolve(root);
    try std.testing.expectEqualStrings("GFX", graph.packages[0].name.?);

    try temporary.dir.rename("Global/GFX@0.37.0", temporary.dir, "Global/GFX@0.37.1", std.testing.io);
    const mismatched = try std.fs.path.join(allocator, &.{ global, "GFX@0.37.1" });
    resolver = Resolver.init(allocator, std.testing.io, global);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(mismatched));
    try std.testing.expectEqualStrings("local package folder and manifest name differ", resolver.diagnostic.?);
}

fn artifactSha256(artifacts: ?std.json.Value, target_name: []const u8, relative_path: []const u8) ?[]const u8 {
    const targets = switch (artifacts orelse return null) {
        .object => |object| object,
        else => return null,
    };
    const entries = switch (targets.get(target_name) orelse return null) {
        .object => |object| object,
        else => return null,
    };
    var iterator = entries.iterator();
    while (iterator.next()) |entry| {
        const artifact = switch (entry.value_ptr.*) {
            .object => |object| object,
            else => continue,
        };
        const path = switch (artifact.get("path") orelse continue) {
            .string => |text| text,
            else => continue,
        };
        if (!std.mem.eql(u8, path, relative_path)) continue;
        return switch (artifact.get("sha256") orelse return null) {
            .string => |text| if (text.len == 64) text else null,
            else => null,
        };
    }
    return null;
}

fn manifestArtifactLessThan(_: void, left: ManifestArtifact, right: ManifestArtifact) bool {
    const target_order = std.mem.order(u8, left.target, right.target);
    if (target_order != .eq) return target_order == .lt;
    return std.mem.lessThan(u8, left.name, right.name);
}

fn belongsTo(module_name: []const u8, package_name: []const u8) bool {
    return std.mem.eql(u8, module_name, package_name) or
        (module_name.len > package_name.len and std.mem.startsWith(u8, module_name, package_name) and
            module_name[package_name.len] == '.');
}

fn workspaceParentDirectory(directory: []const u8) ?[]const u8 {
    if (std.fs.path.dirname(directory)) |parent| return parent;
    if (!std.fs.path.isAbsolute(directory) and !std.mem.eql(u8, directory, ".")) return ".";
    return null;
}

fn validMetadataLine(text: []const u8) bool {
    return text.len != 0 and
        std.mem.trim(u8, text, " \t\r\n").len == text.len and
        std.mem.indexOfAny(u8, text, "\r\n") == null;
}

fn validDevelopmentRepository(url: []const u8) bool {
    const prefix = "https://github.com/";
    if (url.len > 200 or !std.mem.startsWith(u8, url, prefix)) return false;
    const path = url[prefix.len..];
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return false;
    const owner = path[0..slash];
    const repo = path[slash + 1 ..];
    if (owner.len < 1 or owner.len > 39 or repo.len < 1 or repo.len > 100 or
        std.mem.eql(u8, repo, ".") or std.mem.eql(u8, repo, "..")) return false;
    for (owner) |character| if (!std.ascii.isAlphanumeric(character) and character != '-') return false;
    for (repo) |character| if (!std.ascii.isAlphanumeric(character) and character != '-' and
        character != '_' and character != '.') return false;
    return true;
}

test "development repository is an optional GitHub link, not a publication source" {
    try std.testing.expect(validDevelopmentRepository("https://github.com/Silex-Test/Fixture"));
    try std.testing.expect(!validDevelopmentRepository("https://github.com/Silex-Test/Fixture/issues"));
    try std.testing.expect(!validDevelopmentRepository("https://example.com/Silex-Test/Fixture"));
}

fn validLanguageTag(text: []const u8) bool {
    if (text.len < 2 or text.len > 35) return false;
    var parts = std.mem.splitScalar(u8, text, '-');
    const primary = parts.first();
    if (primary.len < 2 or primary.len > 8) return false;
    for (primary) |character| {
        if (!std.ascii.isAlphabetic(character)) return false;
    }
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 8) return false;
        for (part) |character| {
            if (!std.ascii.isAlphanumeric(character)) return false;
        }
    }
    return true;
}

fn translationLessThan(
    _: void,
    left: ManifestDescription.Translation,
    right: ManifestDescription.Translation,
) bool {
    return std.ascii.orderIgnoreCase(left.language, right.language) == .lt;
}

pub fn validExtensionGrant(package_name: []const u8, grant: []const u8) bool {
    if (grant.len <= package_name.len + 1 or !std.mem.startsWith(u8, grant, package_name) or
        grant[package_name.len] != '.') return false;
    const child = grant[package_name.len + 1 ..];
    return std.mem.eql(u8, child, "*") or
        (Modules.validName(child) and std.mem.indexOfScalar(u8, child, '.') == null);
}

fn extensionPolicy(policies: []const ExtensionPolicy, child: []const u8) ?ExtensionPolicy {
    var wildcard: ?ExtensionPolicy = null;
    for (policies) |policy| {
        if (std.mem.eql(u8, policy.name, child)) return policy;
        if (std.mem.endsWith(u8, policy.name, ".*") and
            child.len > policy.name.len - 1 and
            std.mem.startsWith(u8, child, policy.name[0 .. policy.name.len - 1])) wildcard = policy;
    }
    return wildcard;
}

fn equalStrings(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |left_value, right_value| if (!std.mem.eql(u8, left_value, right_value)) return false;
    return true;
}

fn equalExtensionPolicies(left: []const ExtensionPolicy, right: []const ExtensionPolicy) bool {
    if (left.len != right.len) return false;
    for (left, right) |left_policy, right_policy| {
        if (!std.mem.eql(u8, left_policy.name, right_policy.name) or
            left_policy.friend != right_policy.friend or
            left_policy.suite != right_policy.suite or
            left_policy.merge != right_policy.merge) return false;
    }
    return true;
}

fn validSha256(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |character| if (!std.ascii.isDigit(character) and !(character >= 'a' and character <= 'f')) return false;
    return true;
}

fn validRegistryOrigin(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "https://")) {
        const authority = text["https://".len..];
        if (authority.len == 0 or authority.len > 253 or authority[0] == '.' or authority[authority.len - 1] == '.') return false;
        for (authority) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return false;
        }
        return true;
    }
    const prefix = "http://127.0.0.1:";
    if (!std.mem.startsWith(u8, text, prefix)) return false;
    const port = text[prefix.len..];
    if (port.len == 0 or port.len > 5) return false;
    for (port) |byte| if (!std.ascii.isDigit(byte)) return false;
    return (std.fmt.parseInt(u16, port, 10) catch return false) != 0;
}

fn validObjectId(text: []const u8) bool {
    if (text.len != 40 and text.len != 64) return false;
    for (text) |character| if (!std.ascii.isHex(character)) return false;
    return true;
}

fn fileSha256(allocator: Allocator, io: Io, path: []const u8) ![]const u8 {
    const source = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch
        return error.InvalidPackageGraph;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

fn validRelativePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn validSourceDirectory(path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, ':') != null) return false;
    return std.mem.eql(u8, path, ".") or validRelativePath(path);
}

fn sourceRootPath(allocator: Allocator, root: []const u8, sources: []const u8) ![]const u8 {
    if (std.mem.eql(u8, sources, ".")) return allocator.dupe(u8, root);
    return std.fs.path.join(allocator, &.{ root, sources });
}

fn validLibraryName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |character| if (!std.ascii.isAlphanumeric(character) and character != '_' and character != '-' and character != '.' and character != '+') return false;
    return true;
}

fn validArchive(io: Io, path: []const u8, target: TargetModule.Target) bool {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    var signature: [8]u8 = undefined;
    if ((file.readPositionalAll(io, &signature, 0) catch return false) != signature.len or
        !std.mem.eql(u8, &signature, "!<arch>\n")) return false;
    var found_object = false;
    var offset: u64 = signature.len;
    while (offset + 60 <= stat.size) {
        var header: [60]u8 = undefined;
        if ((file.readPositionalAll(io, &header, offset) catch return false) != header.len or
            !std.mem.eql(u8, header[58..60], "`\n")) return false;
        const member_size = std.fmt.parseInt(u64, std.mem.trim(u8, header[48..58], " "), 10) catch return false;
        const data_offset = offset + header.len;
        if (data_offset + member_size > stat.size) return false;
        const raw_name = std.mem.trimEnd(u8, header[0..16], " ");
        var object_offset = data_offset;
        if (std.mem.startsWith(u8, raw_name, "#1/")) {
            const name_size = std.fmt.parseInt(u64, raw_name[3..], 10) catch return false;
            if (name_size > member_size) return false;
            object_offset += name_size;
        }
        var object_header: [20]u8 = undefined;
        if (object_offset + object_header.len <= data_offset + member_size and
            (file.readPositionalAll(io, &object_header, object_offset) catch return false) == object_header.len)
        {
            const matches = if (target.eql(.macos_arm64) or target.eql(.macos_x64))
                std.mem.readInt(u32, object_header[0..4], .little) == macho.MH_MAGIC_64 and
                    std.mem.readInt(u32, object_header[4..8], .little) == @as(u32, @bitCast(if (target.eql(.macos_arm64)) macho.CPU_TYPE_ARM64 else macho.CPU_TYPE_X86_64))
            else if (target.eql(.linux_x64) or target.eql(.linux_arm64))
                std.mem.eql(u8, object_header[0..4], "\x7fELF") and object_header[4] == 2 and object_header[5] == 1 and
                    std.mem.readInt(u16, object_header[16..18], .little) == 1 and
                    std.mem.readInt(u16, object_header[18..20], .little) == @as(u16, if (target.eql(.linux_arm64)) 183 else 62)
            else if (target.eql(.windows_x64))
                std.mem.readInt(u16, object_header[0..2], .little) == 0x8664 and
                    std.mem.readInt(u16, object_header[2..4], .little) != 0
            else if (target.eql(.windows_arm64))
                std.mem.readInt(u16, object_header[0..2], .little) == 0xaa64 and
                    std.mem.readInt(u16, object_header[2..4], .little) != 0
            else
                false;
            if (matches) found_object = true;
        }
        offset = data_offset + member_size + (member_size & 1);
    }
    return found_object;
}

fn boundaryProviderLessThan(_: void, left: BoundaryProvider, right: BoundaryProvider) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn exists(io: Io, path: []const u8) !bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |other| return other,
    };
    return true;
}

fn stringLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn extensionPolicyLessThan(_: void, left: ExtensionPolicy, right: ExtensionPolicy) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn dependencyLessThan(_: void, left: ManifestDependency, right: ManifestDependency) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn reservedContextualRoot(name: []const u8) bool {
    const separator = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const root = name[0..separator];
    return std.mem.eql(u8, root, "Package") or std.mem.eql(u8, root, "Module");
}

fn writeTestArm64Archive(directory: Io.Dir, io: Io, path: []const u8) !void {
    var archive = [_]u8{' '} ** (8 + 60 + 20);
    @memcpy(archive[0..8], "!<arch>\n");
    @memcpy(archive[8..24], "probe.o/        ");
    @memcpy(archive[8 + 48 .. 8 + 58], "20        ");
    @memcpy(archive[8 + 58 .. 8 + 60], "`\n");
    std.mem.writeInt(u32, archive[68..72], macho.MH_MAGIC_64, .little);
    std.mem.writeInt(u32, archive[72..76], @bitCast(macho.CPU_TYPE_ARM64), .little);
    try directory.writeFile(io, .{ .sub_path = path, .data = &archive });
}

fn writeTestArchive(directory: Io.Dir, io: Io, path: []const u8, target: TargetModule.Target) !void {
    var archive = [_]u8{' '} ** (8 + 60 + 20);
    @memcpy(archive[0..8], "!<arch>\n");
    @memcpy(archive[8..24], "probe.o/        ");
    @memcpy(archive[8 + 48 .. 8 + 58], "20        ");
    @memcpy(archive[8 + 58 .. 8 + 60], "`\n");
    if (target.eql(.macos_x64)) {
        std.mem.writeInt(u32, archive[68..72], macho.MH_MAGIC_64, .little);
        std.mem.writeInt(u32, archive[72..76], @bitCast(macho.CPU_TYPE_X86_64), .little);
    } else if (target.eql(.linux_x64) or target.eql(.linux_arm64)) {
        @memcpy(archive[68..72], "\x7fELF");
        archive[72] = 2;
        archive[73] = 1;
        std.mem.writeInt(u16, archive[84..86], 1, .little);
        std.mem.writeInt(u16, archive[86..88], if (target.eql(.linux_arm64)) 183 else 62, .little);
    } else {
        std.mem.writeInt(u16, archive[68..70], if (target.eql(.windows_x64)) 0x8664 else 0xaa64, .little);
        std.mem.writeInt(u16, archive[70..72], 1, .little);
    }
    try directory.writeFile(io, .{ .sub_path = path, .data = &archive });
}

test "inspect and canonically order declared publication artifacts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Native/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Native/Package.json",
        .data =
        \\{"name":"Native","version":"1.0.0","requires":{"silex":">=0.0.0"},"artifacts":{
        \\  "windows-x64":{"Runtime":{"path":"Boundary/windows-x64/Runtime.lib","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}},
        \\  "linux-arm64":{"Runtime":{"path":"Boundary/linux-arm64/libRuntime.a","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
        \\}}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Native" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const manifest = try resolver.inspectPackage(base);
    try std.testing.expectEqual(@as(usize, 2), manifest.artifacts.len);
    try std.testing.expectEqualStrings("linux-arm64", manifest.artifacts[0].target);
    try std.testing.expectEqualStrings("Boundary/linux-arm64/libRuntime.a", manifest.artifacts[0].path);
    try std.testing.expectEqualStrings("windows-x64", manifest.artifacts[1].target);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Native/Package.json",
        .data = "{\"name\":\"Native\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.0.0\"},\"artifacts\":{\"linux-x64\":{\"Runtime\":{\"path\":\"Boundary/libRuntime.a\",\"sha256\":\"ABC\"}}}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.inspectPackage(base));
    try std.testing.expectEqualStrings("artifact sha256 must be a lowercase hexadecimal digest", resolver.diagnostic.?);
}

test "inspect optional package description and authors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Metadata/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data =
        \\{
        \\  "name": "Metadata",
        \\  "version": "1.0.0",
        \\  "description": "Package metadata fixture.",
        \\  "authors": ["Matanek", "Silex contributors"],
        \\  "requires": { "silex": ">=0.0.0" }
        \\}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Metadata" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const manifest = try resolver.inspectPackage(base);
    try std.testing.expectEqualStrings("Package metadata fixture.", manifest.description.?.resolve("fr"));
    try std.testing.expectEqual(@as(usize, 2), manifest.authors.len);
    try std.testing.expectEqualStrings("Matanek", manifest.authors[0]);
    try std.testing.expectEqualStrings("Silex contributors", manifest.authors[1]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data =
        \\{
        \\  "name": "Metadata",
        \\  "version": "1.0.0",
        \\  "description": {
        \\    "fr": "Description localisée.",
        \\    "en": "Localized description."
        \\  },
        \\  "requires": { "silex": ">=0.0.0" }
        \\}
        ,
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    const localized = try resolver.inspectPackage(base);
    try std.testing.expectEqualStrings("Description localisée.", localized.description.?.resolve("fr"));
    try std.testing.expectEqualStrings("Description localisée.", localized.description.?.resolve("fr-CA"));
    try std.testing.expectEqualStrings("Localized description.", localized.description.?.resolve("de"));

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data = "{\"name\":\"Metadata\",\"version\":\"1.0.0\",\"description\":\" padded\",\"requires\":{\"silex\":\">=0.0.0\"}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.inspectPackage(base));
    try std.testing.expectEqualStrings(
        "description must be a non-empty single-line string without surrounding whitespace",
        resolver.diagnostic.?,
    );

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data = "{\"name\":\"Metadata\",\"version\":\"1.0.0\",\"description\":{\"fr\":\"Description.\"},\"requires\":{\"silex\":\">=0.0.0\"}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.inspectPackage(base));
    try std.testing.expectEqualStrings(
        "localized description must contain at least the 'en' translation",
        resolver.diagnostic.?,
    );

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data = "{\"name\":\"Metadata\",\"version\":\"1.0.0\",\"description\":{\"en\":42},\"requires\":{\"silex\":\">=0.0.0\"}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.inspectPackage(base));
    try std.testing.expectEqualStrings("each localized description must be a string", resolver.diagnostic.?);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data = "{\"name\":\"Metadata\",\"version\":\"1.0.0\",\"authors\":[\"Matanek\",\"Matanek\"],\"requires\":{\"silex\":\">=0.0.0\"}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.inspectPackage(base));
    try std.testing.expectEqualStrings("authors must be unique", resolver.diagnostic.?);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Metadata/Package.json",
        .data = "{\"name\":\"Metadata\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.0.0\"}}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    const legacy = try resolver.inspectPackage(base);
    try std.testing.expectEqual(@as(?ManifestDescription, null), legacy.description);
    try std.testing.expectEqual(@as(usize, 0), legacy.authors.len);
}

test "select a manifest source directory for portable platform and target modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(std.testing.io, "Application/Sources");
    try temporary.dir.createDirPath(std.testing.io, "Application/Platform/MacOS/Sources");
    try temporary.dir.createDirPath(std.testing.io, "Application/Target/macos-arm64/Sources");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Application/Package.json",
        .data = "{\"sources\":\"Sources\"}",
    });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Application" });
    var resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    const graph = try resolver.resolve(root);
    try std.testing.expect(graph.explicit);
    try std.testing.expectEqual(@as(usize, 3), graph.packages[0].module_roots.len);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(allocator, &.{ root, "Sources" }),
        graph.packages[0].module_roots[0].path,
    );
    try std.testing.expectEqualStrings(
        try std.fs.path.join(allocator, &.{ root, "Platform", "MacOS", "Sources" }),
        graph.packages[0].module_roots[1].path,
    );
    try std.testing.expectEqualStrings(
        try std.fs.path.join(allocator, &.{ root, "Target", "macos-arm64", "Sources" }),
        graph.packages[0].module_roots[2].path,
    );
}

test "default manifest sources to Module and accept an explicit package root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(std.testing.io, "Default/Module");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "Default/Package.json", .data = "{}" });
    const default_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Default" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const default_graph = try resolver.resolve(default_root);
    try std.testing.expectEqualStrings(
        try std.fs.path.join(allocator, &.{ default_root, "Module" }),
        default_graph.packages[0].module_roots[0].path,
    );

    try temporary.dir.createDirPath(std.testing.io, "Root");
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "Root/Package.json", .data = "{\"sources\":\".\"}" });
    const explicit_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Root" });
    resolver = Resolver.init(allocator, std.testing.io, null);
    const explicit_graph = try resolver.resolve(explicit_root);
    try std.testing.expectEqualStrings(explicit_root, explicit_graph.packages[0].module_roots[0].path);
}

test "reject source directories that escape or ambiguously spell the package root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Application");
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Application" });

    for ([_][]const u8{
        "",
        "/Sources",
        "C:/Sources",
        "../Sources",
        "Sources/../Other",
        "Sources/",
        "Sources\\Nested",
        "./Sources",
        "Sources//Nested",
    }) |sources| {
        try temporary.dir.writeFile(std.testing.io, .{
            .sub_path = "Application/Package.json",
            .data = try std.json.Stringify.valueAlloc(allocator, .{ .sources = sources }, .{}),
        });
        var resolver = Resolver.init(allocator, std.testing.io, null);
        try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
        try std.testing.expectEqualStrings(
            "sources must be '.' or a normalized relative directory inside the package",
            resolver.diagnostic.?,
        );
    }
}

test "parse exact and caret stable versions" {
    try std.testing.expect((try Constraint.parse("=1.4.1")).accepts(try Version.parse("1.4.1")));
    try std.testing.expect(!(try Constraint.parse("=1.4.1")).accepts(try Version.parse("1.4.2")));
    try std.testing.expect((try Constraint.parse("^1.4.0")).accepts(try Version.parse("1.9.0")));
    try std.testing.expect(!(try Constraint.parse("^1.4.0")).accepts(try Version.parse("2.0.0")));
    try std.testing.expect((try Constraint.parse("^0.2.1")).accepts(try Version.parse("0.2.9")));
    try std.testing.expect((try Constraint.parse("^0.2.1")).accepts(try Version.parse("0.3.0")));
    try std.testing.expect(!(try Constraint.parse("^0.2.1")).accepts(try Version.parse("1.0.0")));
    try std.testing.expectError(error.InvalidVersion, Version.parse("1.2.3-beta"));
    try std.testing.expectError(error.InvalidVersion, Version.parse("01.2.3"));
    try std.testing.expectError(error.InvalidConstraint, Constraint.parse("^1.02.3"));
}

test "development dependencies belong only to the root development graph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Canvas/Module");
    try temporary.dir.createDirPath(std.testing.io, "Store/Viewer@1.0.0/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Canvas/Package.json",
        .data = "{\"name\":\"Canvas\",\"version\":\"1.0.0\",\"devDependencies\":{\"Viewer\":\"^1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Store/Viewer@1.0.0/Package.json",
        .data = "{\"name\":\"Viewer\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.0.0\"},\"dependencies\":{\"Canvas\":\"^1.0.0\"}}",
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const canvas = try std.fs.path.join(allocator, &.{ base, "Canvas" });
    const store = try std.fs.path.join(allocator, &.{ base, "Store" });

    var consumer_resolver = Resolver.init(allocator, std.testing.io, store);
    const consumer_graph = try consumer_resolver.resolve(canvas);
    try std.testing.expectEqual(@as(usize, 1), consumer_graph.packages.len);

    var development_resolver = Resolver.init(allocator, std.testing.io, store);
    development_resolver.enableDevelopmentDependencies();
    const development_graph = try development_resolver.resolve(canvas);
    try std.testing.expectEqual(@as(usize, 2), development_graph.packages.len);
    try std.testing.expectEqualStrings("Viewer", development_graph.packages[1].name.?);
    try std.testing.expectEqual(@as(usize, 1), development_graph.packages[1].dependencies.len);
    try std.testing.expectEqual(@as(usize, 0), development_graph.packages[1].dependencies[0].package);

    var missing_resolver = Resolver.init(allocator, std.testing.io, null);
    missing_resolver.enableDevelopmentDependencies();
    try std.testing.expectError(error.InvalidPackageGraph, missing_resolver.resolve(canvas));
    try std.testing.expectEqualStrings(
        "'Viewer' is a development dependency of 'Canvas@1.0.0'. Run: silex install Canvas --dev",
        missing_resolver.diagnostic.?,
    );
}

test "reject a dependency duplicated across runtime and development scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Canvas/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Canvas/Package.json",
        .data = "{\"name\":\"Canvas\",\"version\":\"1.0.0\",\"dependencies\":{\"Viewer\":\"^1.0.0\"},\"devDependencies\":{\"Viewer\":\"^1.0.0\"}}",
    });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Canvas" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
    try std.testing.expectEqualStrings(
        "a package cannot appear in both dependencies and devDependencies",
        resolver.diagnostic.?,
    );
}

test "reserve Package and Module package name roots for contextual module paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    for ([_][]const u8{ "Package", "Package.Tools", "Module", "Module.Tools" }) |name| {
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, name });
        try temporary.dir.createDirPath(std.testing.io, try std.fmt.allocPrint(allocator, "{s}/Module", .{name}));
        try temporary.dir.writeFile(std.testing.io, .{
            .sub_path = try std.fmt.allocPrint(allocator, "{s}/Package.json", .{name}),
            .data = try std.fmt.allocPrint(allocator, "{{\"name\":\"{s}\",\"version\":\"1.0.0\"}}", .{name}),
        });
        var resolver = Resolver.init(allocator, std.testing.io, null);
        try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
        try std.testing.expectEqualStrings(
            "Package and Module are reserved package-name roots",
            resolver.diagnostic.?,
        );
    }
}

test "validate extension permissions and reject wildcard suite and merge members" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "GFX" });

    const cases = [_]struct { source: []const u8, diagnostic: []const u8 }{
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":[\"GFX.UI\"]}",
            .diagnostic = "extensions must be an object mapping direct child package names to permissions",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.UI\":false}}",
            .diagnostic = "extension permissions must be an object",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.UI.Controls\":{}}}",
            .diagnostic = "an extension grant must name one direct child package or use Parent.*",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.UI\":{\"friend\":\"yes\"}}}",
            .diagnostic = "extension permissions must be boolean",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.UI\":{\"trusted\":true}}}",
            .diagnostic = "an extension accepts only friend, suite, and merge permissions",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.*\":{\"friend\":true,\"suite\":true}}}",
            .diagnostic = "suite permission requires an exact package name; wildcard extensions cannot be installed deterministically",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.*\":{\"merge\":true}}}",
            .diagnostic = "merge permission requires an exact package name; wildcard extensions cannot share a module deterministically",
        },
        .{
            .source = "{\"extensions\":{}}",
            .diagnostic = "an application manifest cannot declare extensions",
        },
        .{
            .source = "{\"friends\":[]}",
            .diagnostic = "friends moved into extension permissions; set friend inside the matching extensions entry",
        },
    };
    for (cases) |case| {
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX/Package.json", .data = case.source });
        var resolver = Resolver.init(allocator, std.testing.io, null);
        try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
        try std.testing.expectEqualStrings(case.diagnostic, resolver.diagnostic.?);
    }

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.*\":{\"friend\":true}}}",
    });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const graph = try resolver.resolve(root);
    try std.testing.expectEqualStrings("GFX.*", graph.packages[0].extensions[0].name);
    try std.testing.expect(graph.packages[0].extensions[0].friend);
    try std.testing.expect(!graph.packages[0].extensions[0].suite);
    try std.testing.expect(!graph.packages[0].extensions[0].merge);
}

test "parse exact module merge permission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"extensions\":{\"GFX.Physics\":{\"merge\":true}}}",
    });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "GFX" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const graph = try resolver.resolve(root);
    try std.testing.expect(graph.packages[0].extensions[0].merge);
    try std.testing.expect(!graph.packages[0].extensions[0].friend);
    try std.testing.expect(!graph.packages[0].extensions[0].suite);
}

test "validate package-owned umbrella catalogs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "GFX" });

    const cases = [_]struct { source: []const u8, diagnostic: []const u8 }{
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"catalogs\":{}}",
            .diagnostic = "catalogs must be an array of umbrella module names",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"catalogs\":[false]}",
            .diagnostic = "a catalog must be a module name string",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"catalogs\":[\"Physics.Plugins\"]}",
            .diagnostic = "a catalog must name an umbrella module owned by the package",
        },
        .{
            .source = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"catalogs\":[\"GFX.Plugins\",\"GFX.Plugins\"]}",
            .diagnostic = "catalogs must be unique",
        },
        .{
            .source = "{\"catalogs\":[]}",
            .diagnostic = "an application manifest cannot declare catalogs",
        },
    };
    for (cases) |case| {
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX/Package.json", .data = case.source });
        var resolver = Resolver.init(allocator, std.testing.io, null);
        try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
        try std.testing.expectEqualStrings(case.diagnostic, resolver.diagnostic.?);
    }

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"1.0.0\",\"catalogs\":[\"GFX.Components\",\"GFX.Plugins\"]}",
    });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const graph = try resolver.resolve(root);
    try std.testing.expectEqualStrings("GFX.Components", graph.packages[0].catalogs[0]);
    try std.testing.expectEqualStrings("GFX.Plugins", graph.packages[0].catalogs[1]);
}

test "parse and apply Silex toolchain requirements before package sources" {
    const bounded = try SilexRequirement.parse(">=0.38.0 <0.41.0");
    try std.testing.expect(bounded.accepts(try Version.parse("0.38.0")));
    try std.testing.expect(bounded.accepts(try Version.parse("0.40.9")));
    try std.testing.expect(!bounded.accepts(try Version.parse("0.37.9")));
    try std.testing.expect(!bounded.accepts(try Version.parse("0.41.0")));
    try std.testing.expect((try SilexRequirement.parse(">=0.38.0")).accepts(try Version.parse("1.0.0")));
    try std.testing.expectError(error.InvalidRequirement, SilexRequirement.parse("^0.38.0"));
    try std.testing.expectError(error.InvalidRequirement, SilexRequirement.parse(">=0.41.0 <0.38.0"));
    try std.testing.expectError(error.InvalidRequirement, SilexRequirement.parse(">=0.38.0  <0.41.0"));
    try std.testing.expectError(error.InvalidRequirement, SilexRequirement.parse(" >=0.38.0"));
    try std.testing.expectError(error.InvalidRequirement, SilexRequirement.parse(">=0.38.0 "));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Modern/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Modern/Package.json",
        .data =
        \\{"name":"Modern","version":"1.2.0","requires":{"silex":">=0.39.0 <0.42.0"}}
        ,
    });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Modern" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    resolver.toolchain_version = try Version.parse("0.38.0");
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(root));
    try std.testing.expectEqualStrings(
        "package 'Modern@1.2.0' requires Silex >=0.39.0 <0.42.0, but this toolchain is Silex 0.38.0",
        resolver.diagnostic.?,
    );

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Modern/Package.json",
        .data =
        \\{"name":"Modern","version":"1.2.0","requires":{"silex":">=0.38.0 <0.39.0"}}
        ,
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    resolver.toolchain_version = try Version.parse("0.38.0");
    const graph = try resolver.resolve(root);
    try std.testing.expectEqualStrings("Modern", graph.packages[0].name.?);

    try temporary.dir.createDirPath(std.testing.io, "App");
    try temporary.dir.createDirPath(std.testing.io, "Global/Legacy@1.0.0/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Package.json",
        .data = "{\"dependencies\":{\"Legacy\":\"=1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Legacy@1.0.0/Package.json",
        .data = "{\"name\":\"Legacy\",\"version\":\"1.0.0\"}",
    });
    const app = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "App" });
    const global = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Global" });
    resolver = Resolver.init(allocator, std.testing.io, global);
    resolver.toolchain_version = try Version.parse("0.38.0");
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(app));
    try std.testing.expectEqualStrings(
        "installed package 'Legacy@1.0.0' does not declare requires.silex",
        resolver.diagnostic.?,
    );
}

test "resolve a target-private ARM64 archive and reject escaping paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/macos-arm64");
    try writeTestArm64Archive(temporary.dir, std.testing.io, "Bridge/Boundary/macos-arm64/libBridge.a");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","artifacts":{"macos-arm64":{"Bridge":{"path":"Boundary/macos-arm64/libBridge.a","url":"https://example.com/libBridge.a","sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}},"boundary":{"macos-arm64":{"providers":{"Native":{"archive":"Boundary/macos-arm64/libBridge.a","frameworks":["Metal","Cocoa"]}}}}}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Bridge" });
    var resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    const graph = try resolver.resolve(base);
    try std.testing.expectEqual(@as(usize, 1), graph.packages[0].boundary_providers.len);
    const provider = graph.packages[0].boundary_providers[0];
    try std.testing.expectEqualStrings("Native", provider.name);
    try std.testing.expect(std.mem.endsWith(u8, provider.archive.?, "Boundary/macos-arm64/libBridge.a"));
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", provider.artifact_sha256);
    try std.testing.expectEqualStrings("Cocoa", provider.frameworks[0]);
    try std.testing.expectEqualStrings("Metal", provider.frameworks[1]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"System":{"libraries":["System"]},"Web":{"frameworks":["WebKit"]}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    const system_graph = try resolver.resolve(base);
    try std.testing.expectEqual(@as(usize, 2), system_graph.packages[0].boundary_providers.len);
    try std.testing.expect(system_graph.packages[0].boundary_providers[0].archive == null);
    try std.testing.expect(system_graph.packages[0].boundary_providers[1].archive == null);
    try std.testing.expectEqualStrings("System", system_graph.packages[0].boundary_providers[0].name);
    try std.testing.expectEqualStrings("System", system_graph.packages[0].boundary_providers[0].libraries[0]);
    try std.testing.expectEqualStrings("WebKit", system_graph.packages[0].boundary_providers[1].frameworks[0]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"Native":{"archive":"../libBridge.a"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings("boundary archive must stay inside its package", resolver.diagnostic.?);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"Native":{"archive":"Boundary/macos-arm64/missing.a"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings(
        "boundary archive is missing; run 'silex install <package-directory>'",
        resolver.diagnostic.?,
    );

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Boundary/macos-arm64/invalid.a",
        .data = "not an archive",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"Native":{"archive":"Boundary/macos-arm64/invalid.a"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings("boundary archive does not match its target", resolver.diagnostic.?);
}

test "select exact boundary manifests across the recognized target matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{
        \\  "macos-arm64":{"providers":{"Native":{"libraries":["macos-arm64"]}}},
        \\  "macos-x64":{"providers":{"Native":{"libraries":["macos-x64"]}}},
        \\  "linux-arm64":{"providers":{"Native":{"libraries":["linux-arm64"]}}},
        \\  "linux-x64":{"providers":{"Native":{"libraries":["linux-x64"]}}},
        \\  "windows-arm64":{"providers":{"Native":{"libraries":["windows-arm64"]}}},
        \\  "windows-x64":{"providers":{"Native":{"libraries":["windows-x64"]}}}
        \\}}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Bridge" });

    for (TargetModule.Target.recognized) |target| {
        var resolver = Resolver.initForTarget(allocator, std.testing.io, null, target);
        const graph = try resolver.resolve(base);
        try std.testing.expectEqual(@as(usize, 1), graph.packages[0].boundary_providers.len);
        const provider = graph.packages[0].boundary_providers[0];
        try std.testing.expectEqualStrings("Native", provider.name);
        try std.testing.expectEqual(@as(usize, 1), provider.libraries.len);
        try std.testing.expectEqualStrings(target.name(), provider.libraries[0]);
    }
}

test "resolve Mach-O X64, ELF and COFF boundary archives with system libraries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/macos-x64");
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/linux-x64");
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/linux-arm64");
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/windows-x64");
    try temporary.dir.createDirPath(std.testing.io, "Bridge/Boundary/windows-arm64");
    try writeTestArchive(temporary.dir, std.testing.io, "Bridge/Boundary/macos-x64/libBridge.a", .macos_x64);
    try writeTestArchive(temporary.dir, std.testing.io, "Bridge/Boundary/linux-x64/libBridge.a", .linux_x64);
    try writeTestArchive(temporary.dir, std.testing.io, "Bridge/Boundary/linux-arm64/libBridge.a", .linux_arm64);
    try writeTestArchive(temporary.dir, std.testing.io, "Bridge/Boundary/windows-x64/Bridge.lib", .windows_x64);
    try writeTestArchive(temporary.dir, std.testing.io, "Bridge/Boundary/windows-arm64/Bridge.lib", .windows_arm64);
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path, "Bridge" });

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"macos-x64":{"providers":{"Native":{"archive":"Boundary/macos-x64/libBridge.a","frameworks":["CoreFoundation"]}}}}}
        ,
    });
    var resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_x64);
    var graph = try resolver.resolve(base);
    try std.testing.expectEqualStrings("CoreFoundation", graph.packages[0].boundary_providers[0].frameworks[0]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"linux-x64":{"providers":{"Native":{"archive":"Boundary/linux-x64/libBridge.a","libraries":["pthread","dl","m"]}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .linux_x64);
    graph = try resolver.resolve(base);
    try std.testing.expectEqualStrings("dl", graph.packages[0].boundary_providers[0].libraries[0]);
    try std.testing.expectEqualStrings("m", graph.packages[0].boundary_providers[0].libraries[1]);
    try std.testing.expectEqualStrings("pthread", graph.packages[0].boundary_providers[0].libraries[2]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"linux-arm64":{"providers":{"Native":{"archive":"Boundary/linux-arm64/libBridge.a"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .linux_arm64);
    graph = try resolver.resolve(base);
    try std.testing.expect(std.mem.endsWith(u8, graph.packages[0].boundary_providers[0].archive.?, "Boundary/linux-arm64/libBridge.a"));

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"windows-x64":{"providers":{"Native":{"archive":"Boundary/windows-x64/Bridge.lib","libraries":["user32","stdc++"]}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .windows_x64);
    graph = try resolver.resolve(base);
    try std.testing.expectEqualStrings("stdc++", graph.packages[0].boundary_providers[0].libraries[0]);
    try std.testing.expectEqualStrings("user32", graph.packages[0].boundary_providers[0].libraries[1]);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"windows-arm64":{"providers":{"Native":{"archive":"Boundary/windows-arm64/Bridge.lib"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .windows_arm64);
    graph = try resolver.resolve(base);
    try std.testing.expectEqual(@as(usize, 1), graph.packages[0].boundary_providers.len);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Bridge/Package.json",
        .data =
        \\{"name":"Bridge","version":"1.0.0","boundary":{"windows-x64":{"providers":{"Native":{"archive":"Boundary/windows-arm64/Bridge.lib"}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .windows_x64);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings("boundary archive does not match its target", resolver.diagnostic.?);
}

test "resolve boundary provider requirements from direct package dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Audio/Module");
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Audio/Package.json",
        .data =
        \\{"name":"Audio","version":"1.0.0","dependencies":{"GFX":"=1.0.0"},"boundary":{"macos-arm64":{"providers":{"Mixer":{"requires":["GFX.SDL3"]}}}}}
        ,
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data =
        \\{"name":"GFX","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"SDL3":{"libraries":["System"]}}}}}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    try @import("Packages/TestFixtures.zig").prepareWorkspaceLinks(allocator, std.testing.io, base);
    const audio = try std.fs.path.join(allocator, &.{ base, "Audio" });
    var resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    const graph = try resolver.resolve(audio);
    const requirement = graph.packages[0].boundary_providers[0].requires[0];
    try std.testing.expectEqualStrings("GFX", requirement.package);
    try std.testing.expectEqualStrings("SDL3", requirement.provider);
    try std.testing.expectEqualStrings("SDL3", graph.requiredBoundaryProvider(0, requirement).?.provider.name);

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Audio/Package.json",
        .data =
        \\{"name":"Audio","version":"1.0.0","dependencies":{"GFX":"=1.0.0"},"boundary":{"macos-arm64":{"providers":{"Mixer":{"requires":["GFX.Missing"]}}}}}
        ,
    });
    resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(audio));
    try std.testing.expectEqualStrings(
        "boundary provider 'Audio.Mixer' requires unavailable provider 'GFX.Missing' for target 'macos-arm64'",
        resolver.diagnostic.?,
    );
}

test "resolve boundary provider requirements from the same package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data =
        \\{"name":"GFX","version":"1.0.0","boundary":{"macos-arm64":{"providers":{"SDL3":{"libraries":["System"]},"Mixer":{"requires":["GFX.SDL3"]}}}}}
        ,
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    try @import("Packages/TestFixtures.zig").prepareWorkspaceLinks(allocator, std.testing.io, base);
    const gfx = try std.fs.path.join(allocator, &.{ base, "GFX" });
    var resolver = Resolver.initForTarget(allocator, std.testing.io, null, .macos_arm64);
    const graph = try resolver.resolve(gfx);
    const requirement = graph.packages[0].boundary_providers[0].requires[0];
    const selected = graph.requiredBoundaryProvider(0, requirement).?;
    try std.testing.expectEqual(@as(usize, 0), selected.owner);
    try std.testing.expectEqualStrings("SDL3", selected.provider.name);
}

test "ignore a colocated package and select the newest compatible installed version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(std.testing.io, "App/Math/Module");
    try temporary.dir.createDirPath(std.testing.io, "Global/Math@1.5.0/Module");
    try temporary.dir.createDirPath(std.testing.io, "Global/Math@1.9.0/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Package.json",
        .data = "{\"dependencies\":{\"Math\":\"^1.4.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Math/Package.json",
        .data = "{\"name\":\"Math\",\"version\":\"1.4.1\"}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Math@1.5.0/Package.json",
        .data = "{\"name\":\"Math\",\"version\":\"1.5.0\",\"requires\":{\"silex\":\">=0.38.0 <0.39.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Math@1.9.0/Package.json",
        .data = "{\"name\":\"Math\",\"version\":\"1.9.0\",\"requires\":{\"silex\":\">=0.39.0 <0.40.0\"}}",
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const app = try std.fs.path.join(allocator, &.{ base, "App" });
    const global = try std.fs.path.join(allocator, &.{ base, "Global" });
    var resolver = Resolver.init(allocator, std.testing.io, global);
    resolver.toolchain_version = try Version.parse("0.38.0");
    var graph = try resolver.resolve(app);
    try std.testing.expectEqualStrings("Math", graph.packages[1].name.?);
    try std.testing.expect(graph.packages[1].version.?.eql(try Version.parse("1.5.0")));

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Package.json",
        .data = "{\"dependencies\":{\"Math\":\"^1.5.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Math/Package.json",
        .data = "{\"name\":\"Math\",\"version\":\"1.4.1\"}",
    });
    resolver = Resolver.init(allocator, std.testing.io, global);
    resolver.toolchain_version = try Version.parse("0.38.0");
    graph = try resolver.resolve(app);
    try std.testing.expect(graph.packages[1].version.?.eql(try Version.parse("1.5.0")));
}

test "ignore relative Packages directories in a loose project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(std.testing.io, "Sandbox");
    try temporary.dir.createDirPath(std.testing.io, "Packages/GFX/Module");
    try temporary.dir.createDirPath(std.testing.io, "Packages/STD/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Packages/GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"0.11.0\",\"dependencies\":{\"STD\":\"^0.7.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Packages/STD/Package.json",
        .data = "{\"name\":\"STD\",\"version\":\"0.8.0\"}",
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const sandbox = try std.fs.path.join(allocator, &.{ base, "Sandbox" });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    const graph = try resolver.resolve(sandbox);
    try std.testing.expectEqual(@as(usize, 1), graph.packages.len);
    try std.testing.expectEqual(@as(usize, 0), graph.packages[0].dependencies.len);
}

test "reject path fields conflicts and package cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Package.json",
        .data = "{\"dependencies\":{\"Math\":{\"path\":\"../Math\"}}}",
    });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));

    try temporary.dir.createDirPath(std.testing.io, "A/Module");
    try temporary.dir.createDirPath(std.testing.io, "B/Module");
    try temporary.dir.createDirPath(std.testing.io, ".silex/links");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Package.json",
        .data = "{\"dependencies\":{\"A\":\"=1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "A/Package.json",
        .data = "{\"name\":\"A\",\"version\":\"1.0.0\",\"dependencies\":{\"B\":\"=1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "B/Package.json",
        .data = "{\"name\":\"B\",\"version\":\"1.0.0\",\"dependencies\":{\"A\":\"=1.0.0\"}}",
    });
    const package_a = try std.fs.path.join(allocator, &.{ base, "A" });
    const package_b = try std.fs.path.join(allocator, &.{ base, "B" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = ".silex/links/A.json",
        .data = try std.json.Stringify.valueAlloc(allocator, .{ .path = package_a }, .{}),
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = ".silex/links/B.json",
        .data = try std.json.Stringify.valueAlloc(allocator, .{ .path = package_b }, .{}),
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings("package dependency cycle", resolver.diagnostic.?);
}

test "ascend a relative project root through the current workspace" {
    try std.testing.expectEqualStrings("Packages", workspaceParentDirectory("Packages/App").?);
    try std.testing.expectEqualStrings(".", workspaceParentDirectory("Packages").?);
    try std.testing.expect(workspaceParentDirectory(".") == null);
}

test "resolve qualified identities literally from an injected global root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    try temporary.dir.createDirPath(std.testing.io, "App");
    try temporary.dir.createDirPath(std.testing.io, "Global/Silex.Bootstrap@0.1.7/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Package.json",
        .data = "{\"dependencies\":{\"Silex.Bootstrap\":\"^0.1.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Silex.Bootstrap@0.1.7/Package.json",
        .data = "{\"name\":\"Silex.Bootstrap\",\"version\":\"0.1.7\",\"requires\":{\"silex\":\">=0.38.0\"}}",
    });
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const app = try std.fs.path.join(allocator, &.{ base, "App" });
    const global = try std.fs.path.join(allocator, &.{ base, "Global" });
    var resolver = Resolver.init(allocator, std.testing.io, global);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(app));
    try std.testing.expectEqualStrings(
        "package 'Silex.Bootstrap' requires parent package 'Silex' to authorize its namespace",
        resolver.diagnostic.?,
    );

    try temporary.dir.createDirPath(std.testing.io, "Global/Silex@0.1.0/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "App/Package.json",
        .data = "{\"dependencies\":{\"Silex\":\"^0.1.0\",\"Silex.Bootstrap\":\"^0.1.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Silex@0.1.0/Package.json",
        .data = "{\"name\":\"Silex\",\"version\":\"0.1.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"extensions\":{\"Silex.Bootstrap\":{}}}",
    });
    try temporary.dir.createDirPath(std.testing.io, "Global/Silex@0.1.0/.silex");
    const silex_manifest = try std.fs.path.join(allocator, &.{ global, "Silex@0.1.0", "Package.json" });
    const manifest_sha256 = try fileSha256(allocator, std.testing.io, silex_manifest);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Global/Silex@0.1.0/.silex/source.json",
        .data = try std.fmt.allocPrint(
            allocator,
            "{{\"schema\":3,\"name\":\"Silex\",\"version\":\"0.1.0\",\"repository\":\"https://github.com/Matanek/Silex.git\",\"commit\":\"0123456789abcdef0123456789abcdef01234567\",\"archive_sha256\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"manifest_sha256\":\"{s}\",\"extensions\":[{{\"name\":\"Silex.Bootstrap\",\"friend\":false,\"suite\":false,\"merge\":false}}]}}",
            .{manifest_sha256},
        ),
    });
    resolver = Resolver.init(allocator, std.testing.io, global);
    const graph = try resolver.resolve(app);
    try std.testing.expectEqualStrings("Silex.Bootstrap", graph.packages[2].name.?);
    try std.testing.expect(std.mem.endsWith(u8, graph.packages[2].root, "Silex.Bootstrap@0.1.7"));
}

test "reject incompatible graph constraints missing packages and legacy manifests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Package.json",
        .data = "{\"dependencies\":{\"Missing\":\"=1.0.0\"}}",
    });
    var resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings(
        "package 'application' requires 'Missing' =1.0.0, but no package named 'Missing' is available",
        resolver.diagnostic.?,
    );

    try temporary.dir.createDirPath(std.testing.io, "Missing/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Missing/Package.json",
        .data = "{\"name\":\"Missing\",\"version\":\"1.5.0\"}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Package.json",
        .data = "{\"dependencies\":{\"Missing\":\"=2.0.0\"}}",
    });
    try @import("Packages/TestFixtures.zig").prepareWorkspaceLinks(allocator, std.testing.io, base);
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings(
        "package 'application' requires 'Missing' =2.0.0, but available version 1.5.0 is incompatible",
        resolver.diagnostic.?,
    );

    try temporary.dir.createDirPath(std.testing.io, "A/Module");
    try temporary.dir.createDirPath(std.testing.io, "B/Module");
    try temporary.dir.createDirPath(std.testing.io, "Common/Module");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Package.json",
        .data = "{\"dependencies\":{\"A\":\"=1.0.0\",\"B\":\"=1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "A/Package.json",
        .data = "{\"name\":\"A\",\"version\":\"1.0.0\",\"dependencies\":{\"Common\":\"^1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "B/Package.json",
        .data = "{\"name\":\"B\",\"version\":\"1.0.0\",\"dependencies\":{\"Common\":\"=2.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Common/Package.json",
        .data = "{\"name\":\"Common\",\"version\":\"1.5.0\"}",
    });
    try @import("Packages/TestFixtures.zig").prepareWorkspaceLinks(allocator, std.testing.io, base);
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings(
        "package 'B@1.0.0' requires 'Common' =2.0.0, but version 1.5.0 is already selected",
        resolver.diagnostic.?,
    );

    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "@Module.json",
        .data = "{}",
    });
    resolver = Resolver.init(allocator, std.testing.io, null);
    try std.testing.expectError(error.InvalidPackageGraph, resolver.resolve(base));
    try std.testing.expectEqualStrings(
        "legacy package manifests are not supported; use Package.json",
        resolver.diagnostic.?,
    );
}

test "variant discovery observes additions removals and inactive modules on each resolution" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    var resolver = Resolver.initForTarget(allocator, io, null, .macos_arm64);
    const before = try resolver.moduleRoots(root, "Sources");
    try std.testing.expectEqual(@as(usize, 1), before.active.len);
    try temporary.dir.createDirPath(io, "Platform/Linux/Sources");
    try temporary.dir.createDirPath(io, "Target/macos-arm64/Sources");
    try temporary.dir.writeFile(io, .{ .sub_path = "Platform/Linux/Sources/Other.sx", .data = "" });
    const after = try resolver.moduleRoots(root, "Sources");
    try std.testing.expectEqual(@as(usize, 2), after.active.len);
    try std.testing.expectEqual(Modules.Origin.target, after.active[1].origin);
    try std.testing.expectEqual(@as(usize, 1), after.inactive.len);
    try std.testing.expectEqualStrings("Other", after.inactive[0]);
    try temporary.dir.deleteDir(io, "Target/macos-arm64/Sources");
    const removed = try resolver.moduleRoots(root, "Sources");
    try std.testing.expectEqual(@as(usize, 1), removed.active.len);
    try std.testing.expectEqualDeep(after.inactive, removed.inactive);
}
