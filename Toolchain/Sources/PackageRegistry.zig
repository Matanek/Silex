const std = @import("std");
const Artifacts = @import("Artifacts.zig");
const Modules = @import("Modules.zig");
const Packages = @import("Packages.zig");
const PackageStore = @import("PackageStore.zig");
const TargetModule = @import("Target.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_location = "https://registry.silex-lang.org/v1/index.json";

pub const Request = struct {
    name: []const u8,
    version: ?Packages.Version,

    pub fn parse(text: []const u8) error{InvalidRequest}!Request {
        const separator = std.mem.indexOfScalar(u8, text, '@');
        const name = if (separator) |index| text[0..index] else text;
        if (!Modules.validName(name)) return error.InvalidRequest;
        if (separator) |index| {
            if (index + 1 == text.len or std.mem.indexOfScalar(u8, text[index + 1 ..], '@') != null) return error.InvalidRequest;
            return .{
                .name = name,
                .version = Packages.Version.parse(text[index + 1 ..]) catch return error.InvalidRequest,
            };
        }
        return .{ .name = name, .version = null };
    }
};

pub const Registration = struct {
    name: []const u8,
    repository: []const u8,
};

pub const Registry = struct {
    location: []const u8,
    packages: []const Registration,

    fn find(self: Registry, name: []const u8) ?Registration {
        for (self.packages) |package| if (std.mem.eql(u8, package.name, name)) return package;
        return null;
    }
};

pub const InstallOptions = struct {
    development: bool = false,
    suite: bool = false,
};

pub const Release = struct {
    name: []const u8,
    version: Packages.Version,
    requirement: Packages.SilexRequirement,
    repository: []const u8,
    commit: []const u8,
    dependencies: []const Packages.ManifestDependency = &.{},
    dev_dependencies: []const Packages.ManifestDependency = &.{},
};

pub const ProgressEvent = union(enum) {
    resolve: []const u8,
    received: struct { bytes: usize, total: usize },
    verify: struct { name: []const u8, version: Packages.Version },
    extract: struct { name: []const u8, version: Packages.Version },
    download: struct {
        file: []const u8 = "source",
        size: ?usize = null,
        name: []const u8,
        version: Packages.Version,
    },
    install: struct {
        name: []const u8,
        version: Packages.Version,
    },
    complete: struct {
        name: []const u8,
        version: Packages.Version,
        installed: bool,
    },
    failed: struct {
        name: []const u8,
        version: ?Packages.Version,
        diagnostic: []const u8,
    },
};

const InstalledReleases = std.StringHashMapUnmanaged(PackageStore.InstallResult);

const SuiteFailure = struct {
    name: []const u8,
    version: ?Packages.Version,
    diagnostic: []const u8,
};

pub const ProgressReporter = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, ProgressEvent) void,

    pub fn report(self: ProgressReporter, event: ProgressEvent) void {
        self.callback(self.context, event);
    }
};

const PackageIndex = struct {
    name: []const u8,
    repository: []const u8,
    git_root: []const u8,
    releases: []const Release,

    fn select(
        self: PackageIndex,
        allocator: Allocator,
        request: Request,
        toolchain: Packages.Version,
        diagnostic: *?[]const u8,
    ) error{ OutOfMemory, InvalidRegistry }!Release {
        var selected: ?Release = null;
        var requested_release: ?Release = null;
        for (self.releases) |release| {
            if (request.version) |version| {
                if (!release.version.eql(version)) continue;
                requested_release = release;
            }
            if (!release.requirement.accepts(toolchain)) continue;
            if (selected == null or release.version.order(selected.?.version) == .gt) selected = release;
        }
        if (selected) |release| return release;
        if (requested_release) |release| {
            diagnostic.* = try std.fmt.allocPrint(
                allocator,
                "package '{s}@{d}.{d}.{d}' requires Silex {s}",
                .{ self.name, release.version.major, release.version.minor, release.version.patch, release.requirement.text },
            );
        } else if (request.version) |version| {
            diagnostic.* = try std.fmt.allocPrint(
                allocator,
                "package '{s}@{d}.{d}.{d}' has no release tag",
                .{ request.name, version.major, version.minor, version.patch },
            );
        } else {
            diagnostic.* = try std.fmt.allocPrint(
                allocator,
                "package '{s}' has no tagged release compatible with this Silex toolchain",
                .{request.name},
            );
        }
        return error.InvalidRegistry;
    }

    fn selectDependency(
        self: PackageIndex,
        allocator: Allocator,
        dependency: Packages.ManifestDependency,
        toolchain: Packages.Version,
        diagnostic: *?[]const u8,
    ) error{ OutOfMemory, InvalidRegistry }!Release {
        var selected: ?Release = null;
        for (self.releases) |release| {
            if (!dependency.constraint.accepts(release.version) or !release.requirement.accepts(toolchain)) continue;
            if (selected == null or release.version.order(selected.?.version) == .gt) selected = release;
        }
        if (selected) |release| return release;
        diagnostic.* = try std.fmt.allocPrint(
            allocator,
            "dependency '{s}' has no tagged version satisfying {c}{d}.{d}.{d} for this Silex toolchain",
            .{
                dependency.name,
                if (dependency.constraint.kind == .exact) @as(u8, '=') else @as(u8, '^'),
                dependency.constraint.version.major,
                dependency.constraint.version.minor,
                dependency.constraint.version.patch,
            },
        );
        return error.InvalidRegistry;
    }

    fn selectSuiteMember(
        self: PackageIndex,
        allocator: Allocator,
        parent: Release,
        toolchain: Packages.Version,
        diagnostic: *?[]const u8,
    ) error{ OutOfMemory, InvalidRegistry }!Release {
        var selected: ?Release = null;
        for (self.releases) |release| {
            if (!release.requirement.accepts(toolchain)) continue;
            var compatible = false;
            for (release.dependencies) |dependency| {
                if (std.mem.eql(u8, dependency.name, parent.name) and dependency.constraint.accepts(parent.version)) {
                    compatible = true;
                    break;
                }
            }
            if (!compatible) continue;
            if (selected == null or release.version.order(selected.?.version) == .gt) selected = release;
        }
        if (selected) |release| return release;
        diagnostic.* = try std.fmt.allocPrint(
            allocator,
            "suite member '{s}' has no tagged version compatible with {s}@{d}.{d}.{d} and this Silex toolchain",
            .{ self.name, parent.name, parent.version.major, parent.version.minor, parent.version.patch },
        );
        return error.InvalidRegistry;
    }
};

const RawRegistry = struct {
    schema: u32,
    packages: []const RawRegistration,
};

const RawRegistration = struct {
    name: []const u8,
    repository: []const u8,
};

const RawPackageManifest = struct {
    name: []const u8,
    version: []const u8,
    requires: struct { silex: []const u8 },
    dependencies: ?std.json.Value = null,
    devDependencies: ?std.json.Value = null,
};

const Acquired = struct {
    source: []const u8,
    sha256: []const u8,
};

pub const Client = struct {
    allocator: Allocator,
    download_allocator: Allocator,
    io: Io,
    cache_root: []const u8,
    diagnostic: ?[]const u8 = null,
    progress: ?ProgressReporter = null,

    pub fn init(allocator: Allocator, download_allocator: Allocator, io: Io, cache_root: []const u8) Client {
        return .{
            .allocator = allocator,
            .download_allocator = download_allocator,
            .io = io,
            .cache_root = cache_root,
        };
    }

    pub fn setProgress(self: *Client, reporter: ProgressReporter) void {
        self.progress = reporter;
    }

    pub fn load(self: *Client, location: []const u8) !Registry {
        self.diagnostic = null;
        const source = try self.read(location, "registry index");
        const raw = std.json.parseFromSliceLeaky(RawRegistry, self.allocator, source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch return self.fail("invalid package registry index");
        if (raw.schema != 2) return self.fail("unsupported package registry schema");

        var packages: std.ArrayList(Registration) = .empty;
        for (raw.packages) |package| {
            if (!Modules.validName(package.name)) return self.failFmt("registry contains invalid package name '{s}'", .{package.name});
            if (!validRepository(package.repository, location)) return self.failFmt("package '{s}' has an invalid repository", .{package.name});
            for (packages.items) |existing| if (std.mem.eql(u8, existing.name, package.name)) {
                return self.failFmt("registry contains package '{s}' more than once", .{package.name});
            };
            try packages.append(self.allocator, .{ .name = package.name, .repository = package.repository });
        }
        if (packages.items.len == 0) return self.fail("package registry contains no packages");
        std.mem.sort(Registration, packages.items, {}, registrationLessThan);
        return .{
            .location = try self.allocator.dupe(u8, location),
            .packages = try packages.toOwnedSlice(self.allocator),
        };
    }

    pub fn install(
        self: *Client,
        registry: Registry,
        request: Request,
        toolchain: Packages.Version,
        target: TargetModule.Target,
        store: *PackageStore.Manager,
        options: InstallOptions,
    ) !PackageStore.InstallResult {
        self.diagnostic = null;
        const package = try self.loadPackageIndex(registry, request.name);
        const release = try package.select(self.allocator, request, toolchain, &self.diagnostic);
        var stack: std.ArrayList([]const u8) = .empty;
        var installed: InstalledReleases = .empty;
        defer installed.deinit(self.allocator);
        const result = try self.installRelease(registry, release, toolchain, target, store, &stack, &installed, null);
        var suite_failures: std.ArrayList(SuiteFailure) = .empty;
        defer suite_failures.deinit(self.allocator);
        if (options.suite) {
            for (result.package.extensions) |extension| {
                if (!extension.suite) continue;
                if (installed.get(extension.name)) |existing| {
                    var compatible = false;
                    for (existing.package.dependencies) |dependency| {
                        if (std.mem.eql(u8, dependency.name, release.name) and dependency.constraint.accepts(release.version)) {
                            compatible = true;
                            break;
                        }
                    }
                    if (!compatible) {
                        const diagnostic = try std.fmt.allocPrint(
                            self.allocator,
                            "suite member '{s}' requires an incompatible version of '{s}'",
                            .{ extension.name, release.name },
                        );
                        try self.recordSuiteFailure(&suite_failures, extension.name, existing.package.version, diagnostic);
                    }
                    continue;
                }
                const member = self.loadPackageIndex(registry, extension.name) catch |err| switch (err) {
                    error.InvalidRegistry => {
                        try self.recordSuiteFailure(
                            &suite_failures,
                            extension.name,
                            null,
                            self.diagnostic orelse "cannot resolve suite member",
                        );
                        continue;
                    },
                    else => |other| return other,
                };
                const selected = member.selectSuiteMember(self.allocator, release, toolchain, &self.diagnostic) catch |err| switch (err) {
                    error.InvalidRegistry => {
                        try self.recordSuiteFailure(
                            &suite_failures,
                            extension.name,
                            null,
                            self.diagnostic orelse "cannot select suite member",
                        );
                        continue;
                    },
                    else => |other| return other,
                };
                _ = self.installRelease(registry, selected, toolchain, target, store, &stack, &installed, release) catch |err| switch (err) {
                    error.InvalidRegistry => {
                        try self.recordSuiteFailure(
                            &suite_failures,
                            extension.name,
                            selected.version,
                            self.diagnostic orelse "cannot install suite member",
                        );
                        continue;
                    },
                    else => |other| return other,
                };
            }
        }
        if (options.development) {
            try self.installDependencies(
                registry,
                release.dev_dependencies,
                toolchain,
                target,
                store,
                &stack,
                &installed,
            );
        }
        if (suite_failures.items.len != 0) return self.failSuite(release, suite_failures.items);
        return result;
    }

    pub fn installDevelopmentDependencies(
        self: *Client,
        registry: Registry,
        dependencies: []const Packages.ManifestDependency,
        toolchain: Packages.Version,
        target: TargetModule.Target,
        store: *PackageStore.Manager,
    ) !void {
        var stack: std.ArrayList([]const u8) = .empty;
        var installed: InstalledReleases = .empty;
        defer installed.deinit(self.allocator);
        try self.installDependencies(registry, dependencies, toolchain, target, store, &stack, &installed);
    }

    fn installDependencies(
        self: *Client,
        registry: Registry,
        dependencies: []const Packages.ManifestDependency,
        toolchain: Packages.Version,
        target: TargetModule.Target,
        store: *PackageStore.Manager,
        stack: *std.ArrayList([]const u8),
        installed: *InstalledReleases,
    ) !void {
        for (dependencies) |dependency| {
            if (installed.get(dependency.name)) |existing| {
                const owner = if (stack.items.len == 0) "development dependencies" else stack.items[stack.items.len - 1];
                if (!dependency.constraint.accepts(existing.package.version)) return self.failFmt(
                    "package '{s}' requires an incompatible selected version of '{s}'",
                    .{ owner, dependency.name },
                );
                continue;
            }
            const package = try self.loadPackageIndex(registry, dependency.name);
            const release = try package.selectDependency(self.allocator, dependency, toolchain, &self.diagnostic);
            _ = try self.installRelease(registry, release, toolchain, target, store, stack, installed, null);
        }
    }

    fn installRelease(
        self: *Client,
        registry: Registry,
        release: Release,
        toolchain: Packages.Version,
        target: TargetModule.Target,
        store: *PackageStore.Manager,
        stack: *std.ArrayList([]const u8),
        installed: *InstalledReleases,
        suite_parent: ?Release,
    ) anyerror!PackageStore.InstallResult {
        if (installed.get(release.name)) |existing| {
            if (!existing.package.version.eql(release.version)) return self.failFmt(
                "package '{s}' resolves to both {d}.{d}.{d} and {d}.{d}.{d}",
                .{
                    release.name,
                    existing.package.version.major,
                    existing.package.version.minor,
                    existing.package.version.patch,
                    release.version.major,
                    release.version.minor,
                    release.version.patch,
                },
            );
            return existing;
        }
        for (stack.items) |name| if (std.mem.eql(u8, name, release.name)) {
            return self.failFmt("package dependency cycle includes '{s}'", .{release.name});
        };
        self.report(.{ .download = .{ .name = release.name, .version = release.version } });
        const acquired = try self.acquire(release);
        const manifest = store.inspect(acquired.source) catch |err| switch (err) {
            error.InvalidPackageStore => return self.failFmt(
                "downloaded package '{s}' is invalid: {s}",
                .{ release.name, store.diagnostic orelse "invalid package manifest" },
            ),
            else => |other| return other,
        };
        if (!std.mem.eql(u8, manifest.name, release.name) or
            !manifest.version.eql(release.version) or
            !std.mem.eql(u8, manifest.silex_requirement.text, release.requirement.text))
        {
            return self.failFmt("tagged package '{s}' does not match its Package.json", .{release.name});
        }

        try stack.append(self.allocator, release.name);
        defer _ = stack.pop();
        for (manifest.dependencies) |dependency| {
            if (installed.get(dependency.name)) |existing| {
                if (!dependency.constraint.accepts(existing.package.version)) return self.failFmt(
                    "package '{s}' requires an incompatible selected version of '{s}'",
                    .{ release.name, dependency.name },
                );
                continue;
            }
            const selected = if (suite_parent) |parent| selected: {
                if (!std.mem.eql(u8, dependency.name, parent.name)) break :selected null;
                if (!dependency.constraint.accepts(parent.version)) return self.failFmt(
                    "suite member '{s}' requires an incompatible version of '{s}'",
                    .{ release.name, parent.name },
                );
                break :selected parent;
            } else null;
            const dependency_release = selected orelse dependency: {
                const package = try self.loadPackageIndex(registry, dependency.name);
                break :dependency try package.selectDependency(self.allocator, dependency, toolchain, &self.diagnostic);
            };
            _ = try self.installRelease(registry, dependency_release, toolchain, target, store, stack, installed, suite_parent);
        }
        self.report(.{ .install = .{ .name = release.name, .version = release.version } });
        const result = store.installPublished(acquired.source, target, .{ .git = .{
            .repository = release.repository,
            .commit = release.commit,
            .archive_sha256 = acquired.sha256,
            .extensions = manifest.extensions,
            .catalogs = manifest.catalogs,
        } }) catch |err| switch (err) {
            error.InvalidPackageStore => return self.failFmt(
                "cannot install package '{s}': {s}",
                .{ release.name, store.diagnostic orelse "invalid package" },
            ),
            else => |other| return other,
        };
        try installed.put(self.allocator, release.name, result);
        self.report(.{ .complete = .{
            .name = release.name,
            .version = release.version,
            .installed = result.installed,
        } });
        return result;
    }

    fn loadPackageIndex(self: *Client, registry: Registry, name: []const u8) !PackageIndex {
        self.report(.{ .resolve = name });
        const registration = registry.find(name) orelse return self.failFmt("package '{s}' is not registered", .{name});
        const git_root = try self.synchronizeRepository(registration);
        const tags = try self.runGit(
            git_root,
            &.{ "for-each-ref", "--format=%(refname:strip=2)", "refs/tags" },
            "cannot list package release tags",
        );
        var releases: std.ArrayList(Release) = .empty;
        var lines = std.mem.tokenizeAny(u8, tags, "\r\n");
        while (lines.next()) |tag| {
            if (!std.mem.startsWith(u8, tag, "v")) continue;
            const version = Packages.Version.parse(tag[1..]) catch continue;
            for (releases.items) |existing| if (existing.version.eql(version)) {
                return self.failFmt("repository for '{s}' contains version tag '{s}' more than once", .{ name, tag });
            };
            const reference = try std.fmt.allocPrint(self.allocator, "refs/tags/{s}^{{commit}}", .{tag});
            const commit_source = try self.runGit(git_root, &.{ "rev-parse", reference }, "cannot resolve package release tag");
            const commit = std.mem.trim(u8, commit_source, " \t\r\n");
            if (!validObjectId(commit)) return self.failFmt("package tag '{s}' does not identify a Git commit", .{tag});
            const manifest_ref = try std.fmt.allocPrint(self.allocator, "{s}:Package.json", .{commit});
            const manifest_source = try self.runGit(git_root, &.{ "show", manifest_ref }, "cannot read tagged package manifest");
            const raw = std.json.parseFromSliceLeaky(RawPackageManifest, self.allocator, manifest_source, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            }) catch return self.failFmt("tag '{s}' has an invalid Package.json", .{tag});
            if (!std.mem.eql(u8, raw.name, name) or !std.mem.eql(u8, raw.version, tag[1..])) {
                return self.failFmt("tag '{s}' does not match package '{s}' identity and version", .{ tag, name });
            }
            const requirement = Packages.SilexRequirement.parse(raw.requires.silex) catch
                return self.failFmt("tag '{s}' has an invalid requires.silex", .{tag});
            const dependencies = try self.parseReleaseDependencies(tag, raw.dependencies);
            const dev_dependencies = try self.parseReleaseDependencies(tag, raw.devDependencies);
            try releases.append(self.allocator, .{
                .name = name,
                .version = version,
                .requirement = requirement,
                .repository = registration.repository,
                .commit = try self.allocator.dupe(u8, commit),
                .dependencies = dependencies,
                .dev_dependencies = dev_dependencies,
            });
        }
        return .{
            .name = registration.name,
            .repository = registration.repository,
            .git_root = git_root,
            .releases = try releases.toOwnedSlice(self.allocator),
        };
    }

    fn parseReleaseDependencies(
        self: *Client,
        tag: []const u8,
        value: ?std.json.Value,
    ) ![]const Packages.ManifestDependency {
        const object = if (value) |dependencies| switch (dependencies) {
            .object => |object| object,
            else => return self.failFmt("tag '{s}' has invalid dependencies", .{tag}),
        } else return &.{};
        var result: std.ArrayList(Packages.ManifestDependency) = .empty;
        var iterator = object.iterator();
        while (iterator.next()) |entry| {
            if (!Modules.validName(entry.key_ptr.*)) return self.failFmt("tag '{s}' has an invalid dependency identity", .{tag});
            const text = switch (entry.value_ptr.*) {
                .string => |text| text,
                else => return self.failFmt("tag '{s}' has an invalid dependency constraint", .{tag}),
            };
            try result.append(self.allocator, .{
                .name = entry.key_ptr.*,
                .constraint = Packages.Constraint.parse(text) catch
                    return self.failFmt("tag '{s}' has an invalid dependency constraint", .{tag}),
            });
        }
        return result.toOwnedSlice(self.allocator);
    }

    fn synchronizeRepository(self: *Client, registration: Registration) ![]const u8 {
        const repositories_root = try std.fs.path.join(self.allocator, &.{ self.cache_root, "repositories" });
        const folder = try std.fmt.allocPrint(self.allocator, "{s}.git", .{registration.name});
        const git_root = try std.fs.path.join(self.allocator, &.{ repositories_root, folder });
        if (!try pathExists(self.io, git_root)) {
            try Io.Dir.cwd().createDirPath(self.io, repositories_root);
            _ = try self.run(&.{ "git", "init", "--bare", "--quiet", git_root }, "cannot initialize package repository cache");
            _ = try self.runGit(git_root, &.{ "remote", "add", "origin", registration.repository }, "cannot configure package repository cache");
        } else {
            const remote_source = try self.runGit(git_root, &.{ "remote", "get-url", "origin" }, "cannot inspect package repository cache");
            const remote = std.mem.trim(u8, remote_source, " \t\r\n");
            if (!std.mem.eql(u8, remote, registration.repository)) {
                return self.failFmt("cached repository for '{s}' does not match the registry", .{registration.name});
            }
        }
        _ = try self.runGit(
            git_root,
            &.{ "fetch", "--quiet", "--filter=blob:none", "origin", "refs/tags/v*:refs/tags/v*" },
            "cannot fetch package release tags",
        );
        return git_root;
    }

    fn acquire(self: *Client, release: Release) !Acquired {
        const version = try versionText(self.allocator, release.version);
        const label = try std.fmt.allocPrint(self.allocator, "{s}@{s}-{s}", .{ release.name, version, release.commit[0..12] });
        const archive_relative = try std.fmt.allocPrint(self.allocator, "downloads/{s}.tar.gz", .{label});
        const archive_path = try std.fs.path.join(self.allocator, &.{ self.cache_root, archive_relative });
        const source_relative = try std.fmt.allocPrint(self.allocator, "sources/{s}", .{label});
        if (!try pathExists(self.io, archive_path)) {
            if (std.fs.path.dirname(archive_path)) |parent| try Io.Dir.cwd().createDirPath(self.io, parent);
            const prefix = try std.fmt.allocPrint(self.allocator, "{s}-{s}/", .{ release.name, version });
            const output = try std.fmt.allocPrint(self.allocator, "--output={s}", .{archive_path});
            const prefix_option = try std.fmt.allocPrint(self.allocator, "--prefix={s}", .{prefix});
            const repository_folder = try std.fmt.allocPrint(self.allocator, "{s}.git", .{release.name});
            const git_root = try std.fs.path.join(self.allocator, &.{ self.cache_root, "repositories", repository_folder });
            _ = try self.runGit(
                git_root,
                &.{ "archive", "--format=tar.gz", prefix_option, output, release.commit },
                "cannot create package archive from its release tag",
            );
        }
        const sha256 = try sha256File(self.allocator, self.io, archive_path);
        const source_url = if (std.mem.startsWith(u8, release.repository, "https://"))
            try std.fmt.allocPrint(self.allocator, "{s}/archive/{s}.tar.gz", .{ release.repository[0 .. release.repository.len - ".git".len], release.commit })
        else
            try std.fmt.allocPrint(self.allocator, "https://registry.silex-lang.org/source/{s}.tar.gz", .{release.commit});
        var installer = Artifacts.Installer.init(self.allocator, self.download_allocator, self.io);
        _ = installer.installTool(self.cache_root, .{
            .name = label,
            .path = archive_relative,
            .url = source_url,
            .sha256 = sha256,
            .archive = .{
                .format = .tar_gz,
                .into = source_relative,
                .provides = "Package.json",
                .strip_components = 1,
            },
        }) catch |err| switch (err) {
            error.InvalidManifest => return self.failFmt(
                "cannot acquire package '{s}': {s}",
                .{ label, installer.diagnostic orelse "invalid package archive" },
            ),
            else => |other| return other,
        };
        return .{
            .source = try std.fs.path.join(self.allocator, &.{ self.cache_root, source_relative }),
            .sha256 = sha256,
        };
    }

    fn read(self: *Client, location: []const u8, label: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, location, "https://")) return self.fetch(location);
        if (std.mem.indexOf(u8, location, "://") != null) return self.fail("package registry must use HTTPS");
        return Io.Dir.cwd().readFileAlloc(self.io, location, self.allocator, .limited(4 * 1024 * 1024)) catch |err| {
            return self.failFmt("cannot read {s} '{s}': {t}", .{ label, location, err });
        };
    }

    fn fetch(self: *Client, url: []const u8) ![]const u8 {
        var output: Io.Writer.Allocating = .init(self.download_allocator);
        defer output.deinit();
        var http: std.http.Client = .{ .allocator = self.download_allocator, .io = self.io };
        defer http.deinit();
        const response = http.fetch(.{
            .location = .{ .url = url },
            .response_writer = &output.writer,
            .headers = .{ .user_agent = .{ .override = "Silex package registry" } },
        }) catch |err| return self.failFmt("cannot download package registry: {t}", .{err});
        if (response.status.class() != .success) return self.failFmt("cannot download package registry: HTTP {d}", .{@intFromEnum(response.status)});
        if (output.written().len > 4 * 1024 * 1024) return self.fail("package registry exceeds 4 MiB");
        return self.allocator.dupe(u8, output.written());
    }

    fn runGit(self: *Client, root: []const u8, arguments: []const []const u8, context: []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.allocator, &.{ "git", "-C", root });
        try argv.appendSlice(self.allocator, arguments);
        return self.run(argv.items, context);
    }

    fn run(self: *Client, arguments: []const []const u8, context: []const u8) ![]const u8 {
        const result = std.process.run(self.download_allocator, self.io, .{
            .argv = arguments,
            .stdout_limit = .limited(16 * 1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        }) catch |err| return self.failFmt("{s}: {t}", .{ context, err });
        defer self.download_allocator.free(result.stdout);
        defer self.download_allocator.free(result.stderr);
        const success = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!success) {
            const detail = std.mem.trim(u8, result.stderr, " \t\r\n");
            return self.failFmt("{s}: {s}", .{ context, if (detail.len == 0) "git failed" else detail });
        }
        return self.allocator.dupe(u8, result.stdout);
    }

    fn report(self: *Client, event: ProgressEvent) void {
        if (self.progress) |reporter| reporter.report(event);
    }

    fn recordSuiteFailure(
        self: *Client,
        failures: *std.ArrayList(SuiteFailure),
        name: []const u8,
        version: ?Packages.Version,
        diagnostic: []const u8,
    ) !void {
        try failures.append(self.allocator, .{
            .name = name,
            .version = version,
            .diagnostic = diagnostic,
        });
        self.report(.{ .failed = .{
            .name = name,
            .version = version,
            .diagnostic = diagnostic,
        } });
    }

    fn failSuite(self: *Client, parent: Release, failures: []const SuiteFailure) error{ OutOfMemory, IncompleteSuite } {
        var output: Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();
        output.writer.print(
            "suite '{s}@{d}.{d}.{d}' completed with {d} failed member{s}",
            .{
                parent.name,
                parent.version.major,
                parent.version.minor,
                parent.version.patch,
                failures.len,
                if (failures.len == 1) "" else "s",
            },
        ) catch return error.OutOfMemory;
        for (failures) |failure| {
            output.writer.print("\n  {s}: {s}", .{ failure.name, failure.diagnostic }) catch return error.OutOfMemory;
        }
        self.diagnostic = try output.toOwnedSlice();
        return error.IncompleteSuite;
    }

    fn fail(self: *Client, message: []const u8) error{InvalidRegistry} {
        self.diagnostic = message;
        return error.InvalidRegistry;
    }

    fn failFmt(self: *Client, comptime format: []const u8, arguments: anytype) error{ OutOfMemory, InvalidRegistry } {
        self.diagnostic = try std.fmt.allocPrint(self.allocator, format, arguments);
        return error.InvalidRegistry;
    }
};

fn registrationLessThan(_: void, left: Registration, right: Registration) bool {
    return std.mem.order(u8, left.name, right.name) == .lt;
}

fn validRepository(repository: []const u8, registry_location: []const u8) bool {
    if (std.mem.startsWith(u8, repository, "https://") and std.mem.endsWith(u8, repository, ".git")) return true;
    if (std.mem.startsWith(u8, registry_location, "https://")) return false;
    return std.fs.path.isAbsolute(repository) or std.mem.indexOfAny(u8, repository, "/\\") != null;
}

fn validObjectId(value: []const u8) bool {
    if (value.len != 40 and value.len != 64) return false;
    for (value) |character| if (!std.ascii.isHex(character)) return false;
    return true;
}

fn versionText(allocator: Allocator, version: Packages.Version) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{d}.{d}.{d}", .{ version.major, version.minor, version.patch });
}

fn sha256File(allocator: Allocator, io: Io, path: []const u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var offset: u64 = 0;
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const amount = try file.readPositionalAll(io, &buffer, offset);
        if (amount == 0) break;
        hasher.update(buffer[0..amount]);
        offset += amount;
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}

fn pathExists(io: Io, path: []const u8) !bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |other| return other,
    };
    return true;
}

test "parse package requests" {
    const latest = try Request.parse("STD");
    try std.testing.expectEqualStrings("STD", latest.name);
    try std.testing.expect(latest.version == null);
    const exact = try Request.parse("GFX@0.22.0");
    try std.testing.expect(exact.version.?.eql(try Packages.Version.parse("0.22.0")));
    try std.testing.expectError(error.InvalidRequest, Request.parse("../STD"));
    try std.testing.expectError(error.InvalidRequest, Request.parse("STD@latest"));
}

test "load repository-only registry and select newest compatible release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "Registry");
    const relative_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const base = try Io.Dir.cwd().realPathFileAlloc(std.testing.io, relative_base, allocator);
    const repository = try std.fs.path.join(allocator, &.{ base, "STD.git" });
    const registry_path = try std.fs.path.join(allocator, &.{ base, "Registry", "index.json" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Registry/index.json",
        .data = try std.fmt.allocPrint(allocator, "{{\"schema\":2,\"packages\":[{{\"name\":\"STD\",\"repository\":\"{s}\"}}]}}", .{repository}),
    });
    var client = Client.init(allocator, std.testing.allocator, std.testing.io, try std.fs.path.join(allocator, &.{ base, "Cache" }));
    const registry = try client.load(registry_path);
    try std.testing.expectEqualStrings(repository, registry.find("STD").?.repository);

    const package: PackageIndex = .{
        .name = "STD",
        .repository = repository,
        .git_root = repository,
        .releases = &.{
            .{
                .name = "STD",
                .version = try Packages.Version.parse("0.15.0"),
                .requirement = try Packages.SilexRequirement.parse(">=0.38.0 <0.39.0"),
                .repository = repository,
                .commit = "0123456789abcdef0123456789abcdef01234567",
            },
            .{
                .name = "STD",
                .version = try Packages.Version.parse("0.16.0"),
                .requirement = try Packages.SilexRequirement.parse(">=0.39.0 <0.40.0"),
                .repository = repository,
                .commit = "1123456789abcdef0123456789abcdef01234567",
            },
        },
    };
    var diagnostic: ?[]const u8 = null;
    const selected = try package.select(allocator, try Request.parse("STD"), try Packages.Version.parse("0.38.0"), &diagnostic);
    try std.testing.expect(selected.version.eql(try Packages.Version.parse("0.15.0")));
}

const TestProgressRecorder = struct {
    resolved_suite: bool = false,
    downloaded_suite: bool = false,
    installed_suite: bool = false,
    completed_suite: bool = false,
    failed_audio: bool = false,
    std_resolutions: usize = 0,
    std_completions: usize = 0,
    ui_completions: usize = 0,

    fn report(context: *anyopaque, event: ProgressEvent) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        switch (event) {
            .received, .verify, .extract => {},
            .resolve => |name| {
                if (std.mem.eql(u8, name, "GFX.UI")) self.resolved_suite = true;
                if (std.mem.eql(u8, name, "STD")) self.std_resolutions += 1;
            },
            .download => |package| {
                if (std.mem.eql(u8, package.name, "GFX.UI")) self.downloaded_suite = true;
            },
            .install => |package| {
                if (std.mem.eql(u8, package.name, "GFX.UI")) self.installed_suite = true;
            },
            .complete => |package| {
                if (std.mem.eql(u8, package.name, "GFX.UI")) self.completed_suite = true;
                if (std.mem.eql(u8, package.name, "GFX.UI")) self.ui_completions += 1;
                if (std.mem.eql(u8, package.name, "STD")) self.std_completions += 1;
            },
            .failed => |package| {
                if (std.mem.eql(u8, package.name, "GFX.Audio")) self.failed_audio = true;
            },
        }
    }
};

test "install tagged package dependencies and opt-in suites from registered Git repositories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "STD/Module");
    try temporary.dir.createDirPath(std.testing.io, "GFX/Module");
    try temporary.dir.createDirPath(std.testing.io, "GFX.Audio/Module");
    try temporary.dir.createDirPath(std.testing.io, "GFX.UI/Module");
    try temporary.dir.createDirPath(std.testing.io, "GFX.Dev/Module");
    try temporary.dir.createDirPath(std.testing.io, "Registry");
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "STD/Package.json",
        .data = "{\"name\":\"STD\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.38.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "STD/Module/Text.sx", .data = "public func value() int { return 1 }" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"2.0.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"extensions\":{\"GFX.UI\":{\"friend\":true,\"suite\":true,\"merge\":true}},\"catalogs\":[\"GFX.Plugins\"],\"dependencies\":{\"STD\":\"^1.0.0\"},\"devDependencies\":{\"GFX.Dev\":\"^1.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX/Module/Drawing.sx", .data = "public func value() int { return 2 }" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX.Audio/Package.json",
        .data = "{\"name\":\"GFX.Audio\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"dependencies\":{\"GFX\":\"^3.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX.Audio/Module/@Module.sx", .data = "public func value() int { return 5 }" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX.UI/Package.json",
        .data = "{\"name\":\"GFX.UI\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"dependencies\":{\"GFX\":\"^2.0.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX.UI/Module/@Module.sx", .data = "public func value() int { return 3 }" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX.Dev/Package.json",
        .data = "{\"name\":\"GFX.Dev\",\"version\":\"1.0.0\",\"requires\":{\"silex\":\">=0.38.0\"}}",
    });
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "GFX.Dev/Module/@Module.sx", .data = "public func value() int { return 4 }" });
    const relative_base = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &temporary.sub_path });
    const base = try Io.Dir.cwd().realPathFileAlloc(std.testing.io, relative_base, allocator);
    const std_root = try std.fs.path.join(allocator, &.{ base, "STD" });
    const gfx_root = try std.fs.path.join(allocator, &.{ base, "GFX" });
    const audio_root = try std.fs.path.join(allocator, &.{ base, "GFX.Audio" });
    const ui_root = try std.fs.path.join(allocator, &.{ base, "GFX.UI" });
    const dev_root = try std.fs.path.join(allocator, &.{ base, "GFX.Dev" });
    const std_repository = try std.fs.path.join(allocator, &.{ base, "STD.git" });
    const gfx_repository = try std.fs.path.join(allocator, &.{ base, "GFX.git" });
    const audio_repository = try std.fs.path.join(allocator, &.{ base, "GFX.Audio.git" });
    const ui_repository = try std.fs.path.join(allocator, &.{ base, "GFX.UI.git" });
    const dev_repository = try std.fs.path.join(allocator, &.{ base, "GFX.Dev.git" });
    try testGit(allocator, std_root, &.{ "init", "--quiet", "--initial-branch=main" });
    try testGit(allocator, std_root, &.{ "add", "." });
    try testGit(allocator, std_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "STD" });
    try testGit(allocator, std_root, &.{ "tag", "v1.0.0" });
    try testGit(allocator, base, &.{ "clone", "--quiet", "--bare", "STD", "STD.git" });
    try testGit(allocator, gfx_root, &.{ "init", "--quiet", "--initial-branch=main" });
    try testGit(allocator, gfx_root, &.{ "add", "." });
    try testGit(allocator, gfx_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX" });
    try testGit(allocator, gfx_root, &.{ "tag", "v2.0.0" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX/Package.json",
        .data = "{\"name\":\"GFX\",\"version\":\"2.1.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"extensions\":{\"GFX.Audio\":{\"suite\":true},\"GFX.UI\":{\"friend\":true,\"suite\":true,\"merge\":true}},\"catalogs\":[\"GFX.Plugins\"],\"dependencies\":{\"STD\":\"^1.0.0\"},\"devDependencies\":{\"GFX.Dev\":\"^1.0.0\"}}",
    });
    try testGit(allocator, gfx_root, &.{ "add", "Package.json" });
    try testGit(allocator, gfx_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX 2.1" });
    try testGit(allocator, gfx_root, &.{ "tag", "v2.1.0" });
    try testGit(allocator, base, &.{ "clone", "--quiet", "--bare", "GFX", "GFX.git" });
    try testGit(allocator, audio_root, &.{ "init", "--quiet", "--initial-branch=main" });
    try testGit(allocator, audio_root, &.{ "add", "." });
    try testGit(allocator, audio_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX.Audio" });
    try testGit(allocator, audio_root, &.{ "tag", "v1.0.0" });
    try testGit(allocator, base, &.{ "clone", "--quiet", "--bare", "GFX.Audio", "GFX.Audio.git" });
    try testGit(allocator, ui_root, &.{ "init", "--quiet", "--initial-branch=main" });
    try testGit(allocator, ui_root, &.{ "add", "." });
    try testGit(allocator, ui_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX.UI 1" });
    try testGit(allocator, ui_root, &.{ "tag", "v1.0.0" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "GFX.UI/Package.json",
        .data = "{\"name\":\"GFX.UI\",\"version\":\"2.0.0\",\"requires\":{\"silex\":\">=0.38.0\"},\"dependencies\":{\"GFX\":\"^3.0.0\"}}",
    });
    try testGit(allocator, ui_root, &.{ "add", "Package.json" });
    try testGit(allocator, ui_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX.UI 2" });
    try testGit(allocator, ui_root, &.{ "tag", "v2.0.0" });
    try testGit(allocator, base, &.{ "clone", "--quiet", "--bare", "GFX.UI", "GFX.UI.git" });
    try testGit(allocator, dev_root, &.{ "init", "--quiet", "--initial-branch=main" });
    try testGit(allocator, dev_root, &.{ "add", "." });
    try testGit(allocator, dev_root, &.{ "-c", "user.name=Silex Test", "-c", "user.email=test@silex.local", "commit", "--quiet", "-m", "GFX.Dev" });
    try testGit(allocator, dev_root, &.{ "tag", "v1.0.0" });
    try testGit(allocator, base, &.{ "clone", "--quiet", "--bare", "GFX.Dev", "GFX.Dev.git" });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "Registry/index.json",
        .data = try std.fmt.allocPrint(
            allocator,
            "{{\"schema\":2,\"packages\":[{{\"name\":\"GFX\",\"repository\":\"{s}\"}},{{\"name\":\"GFX.Audio\",\"repository\":\"{s}\"}},{{\"name\":\"GFX.Dev\",\"repository\":\"{s}\"}},{{\"name\":\"GFX.UI\",\"repository\":\"{s}\"}},{{\"name\":\"STD\",\"repository\":\"{s}\"}}]}}",
            .{ gfx_repository, audio_repository, dev_repository, ui_repository, std_repository },
        ),
    });

    const cache = try std.fs.path.join(allocator, &.{ base, "Cache" });
    const registry_path = try std.fs.path.join(allocator, &.{ base, "Registry", "index.json" });
    var client = Client.init(allocator, std.testing.allocator, std.testing.io, cache);
    const registry = try client.load(registry_path);

    const minimal_store_root = try std.fs.path.join(allocator, &.{ base, "MinimalStore", "packages" });
    var minimal_store = PackageStore.Manager.init(allocator, std.testing.allocator, std.testing.io, minimal_store_root);
    var minimal_progress: TestProgressRecorder = .{};
    client.setProgress(.{ .context = &minimal_progress, .callback = TestProgressRecorder.report });
    const minimal_result = try client.install(
        registry,
        try Request.parse("GFX@2.1.0"),
        try Packages.Version.parse("0.38.0"),
        .macos_arm64,
        &minimal_store,
        .{},
    );
    try std.testing.expectEqualStrings("GFX", minimal_result.package.name);
    try std.testing.expectEqual(@as(usize, 1), minimal_progress.std_resolutions);
    try std.testing.expectEqual(@as(usize, 1), minimal_progress.std_completions);
    try std.testing.expectEqual(@as(usize, 0), minimal_progress.ui_completions);
    try std.testing.expect(!minimal_progress.resolved_suite);
    try std.testing.expect(!minimal_progress.failed_audio);
    try std.testing.expect(try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ minimal_store_root, "STD@1.0.0" })));
    try std.testing.expect(!try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ minimal_store_root, "GFX.Audio@1.0.0" })));
    try std.testing.expect(!try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ minimal_store_root, "GFX.UI@1.0.0" })));

    const store_root = try std.fs.path.join(allocator, &.{ base, "SuiteStore", "packages" });
    var store = PackageStore.Manager.init(allocator, std.testing.allocator, std.testing.io, store_root);
    var progress: TestProgressRecorder = .{};
    client.setProgress(.{ .context = &progress, .callback = TestProgressRecorder.report });
    const result = client.install(
        registry,
        try Request.parse("GFX@2.0.0"),
        try Packages.Version.parse("0.38.0"),
        .macos_arm64,
        &store,
        .{ .suite = true },
    ) catch |err| {
        std.debug.print("package registry integration failed: {s}\n", .{client.diagnostic orelse store.diagnostic orelse @errorName(err)});
        return err;
    };
    try std.testing.expectEqualStrings("GFX", result.package.name);
    try std.testing.expectEqualStrings("GFX.UI", result.package.extensions[0].name);
    try std.testing.expect(result.package.extensions[0].friend);
    try std.testing.expect(result.package.extensions[0].suite);
    try std.testing.expect(result.package.extensions[0].merge);
    try std.testing.expect(progress.resolved_suite);
    try std.testing.expect(progress.downloaded_suite);
    try std.testing.expect(progress.installed_suite);
    try std.testing.expect(progress.completed_suite);
    try std.testing.expectEqual(@as(usize, 1), progress.std_resolutions);
    try std.testing.expectEqual(@as(usize, 1), progress.std_completions);
    try std.testing.expectEqual(@as(usize, 1), progress.ui_completions);
    try std.testing.expectEqualStrings("GFX.Plugins", result.package.catalogs[0]);
    try std.testing.expect(try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ store_root, "STD@1.0.0" })));
    try std.testing.expect(try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ store_root, "GFX.UI@1.0.0" })));
    try std.testing.expect(!try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ store_root, "GFX.UI@2.0.0" })));
    try std.testing.expect(!try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ store_root, "GFX.Dev@1.0.0" })));
    try std.testing.expect(try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ store_root, "GFX@2.0.0", ".silex", "source.json" })));

    const incomplete_store_root = try std.fs.path.join(allocator, &.{ base, "IncompleteStore", "packages" });
    var incomplete_store = PackageStore.Manager.init(allocator, std.testing.allocator, std.testing.io, incomplete_store_root);
    try std.testing.expectError(error.IncompleteSuite, client.install(
        registry,
        try Request.parse("GFX@2.1.0"),
        try Packages.Version.parse("0.38.0"),
        .macos_arm64,
        &incomplete_store,
        .{ .suite = true },
    ));
    try std.testing.expect(progress.failed_audio);
    try std.testing.expectEqual(@as(usize, 2), progress.ui_completions);
    try std.testing.expect(try pathExists(std.testing.io, try std.fs.path.join(allocator, &.{ incomplete_store_root, "GFX.UI@1.0.0" })));
    try std.testing.expect(std.mem.indexOf(u8, client.diagnostic orelse "", "completed with 1 failed member") != null);

    const development_store_root = try std.fs.path.join(allocator, &.{ base, "DevelopmentStore", "packages" });
    var development_store = PackageStore.Manager.init(allocator, std.testing.allocator, std.testing.io, development_store_root);
    _ = try client.install(
        registry,
        try Request.parse("GFX@2.0.0"),
        try Packages.Version.parse("0.38.0"),
        .macos_arm64,
        &development_store,
        .{ .development = true },
    );
    try std.testing.expect(try pathExists(
        std.testing.io,
        try std.fs.path.join(allocator, &.{ development_store_root, "GFX.Dev@1.0.0" }),
    ));
    try std.testing.expect(!try pathExists(
        std.testing.io,
        try std.fs.path.join(allocator, &.{ development_store_root, "GFX.UI@1.0.0" }),
    ));

    const complete_store_root = try std.fs.path.join(allocator, &.{ base, "CompleteStore", "packages" });
    var complete_store = PackageStore.Manager.init(allocator, std.testing.allocator, std.testing.io, complete_store_root);
    _ = try client.install(
        registry,
        try Request.parse("GFX@2.0.0"),
        try Packages.Version.parse("0.38.0"),
        .macos_arm64,
        &complete_store,
        .{ .development = true, .suite = true },
    );
    try std.testing.expect(try pathExists(
        std.testing.io,
        try std.fs.path.join(allocator, &.{ complete_store_root, "GFX.Dev@1.0.0" }),
    ));
    try std.testing.expect(try pathExists(
        std.testing.io,
        try std.fs.path.join(allocator, &.{ complete_store_root, "GFX.UI@1.0.0" }),
    ));
}

fn testGit(allocator: Allocator, root: []const u8, arguments: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "-C", root });
    try argv.appendSlice(allocator, arguments);
    const result = try std.process.run(allocator, std.testing.io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("test git command failed: {s}\n", .{result.stderr});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}
