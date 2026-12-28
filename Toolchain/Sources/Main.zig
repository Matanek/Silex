const std = @import("std");
const build_options = @import("build_options");
const Artifacts = @import("Artifacts.zig");
const Boundary = @import("Boundary.zig");
const BackendTransfer = @import("BackendTransfer.zig");
const Cli = @import("Cli.zig");
const CliProgress = @import("CliProgress.zig");
const CompilationCache = @import("CompilationCache.zig");
const CompilationTrace = @import("CompilationTrace.zig");
const DebugOptimizer = @import("Optimize/Debug.zig");
const DataRoot = @import("DataRoot.zig");
const ProgramScope = @import("ProgramScope.zig");
const Lower = @import("Arm64/Lower.zig");
const Arm64Encoder = @import("Arm64/Encoder.zig");
const Arm64Object = @import("Arm64/Object.zig");
const Interpreter = @import("Interpreter.zig");
const InterpreterCapabilities = @import("Interpreter/Capabilities.zig");
const Ir = @import("Ir.zig");
const Lsp = @import("Lsp/Server.zig");
const LlvmBackend = @import("LlvmBackend.zig");
const MachO = @import("MacOS/MachO.zig");
const MachOObject = @import("MacOS/Object.zig");
const MachOX64 = @import("MacOS/X64.zig");
const MachOX64Object = @import("MacOS/X64Object.zig");
const MacOSLink = @import("MacOS/Link.zig");
const Elf = @import("Linux/Elf.zig");
const X64Encoder = @import("X64/Encoder.zig");
const X64Object = @import("X64/Object.zig");
const X64RegisterAllocation = @import("X64/RegisterAllocation.zig");
const PE = @import("Windows/PE.zig");
const WindowsImports = @import("Windows/Imports.zig");
const NativeLink = @import("NativeLink.zig");
const NativeTermination = @import("NativeTermination.zig");
const ReleaseOptimizer = @import("Optimize/Release.zig");
const ReleaseVerifier = @import("Optimize/Verifier.zig");
const Project = @import("Project.zig");
const ProjectPaths = @import("Project/Paths.zig");
const ProjectLookup = @import("Project/Lookup.zig");
const RunEntryDiscovery = @import("RunEntryDiscovery.zig");
const Packages = @import("Packages.zig");
const PackageRegistry = @import("PackageRegistry.zig");
const PackageRegistryV2 = @import("PackageRegistryV2.zig");
const PackageLock = @import("PackageLock.zig");
const PackageRegistration = @import("PackageRegistration.zig");
const PackagePublication = @import("PackagePublication.zig");
const PackagePublishClient = @import("PackagePublishClient.zig");
const GitHubRegistration = @import("GitHubRegistration.zig");
const RegistryLogin = @import("RegistryLogin.zig");
const PackageStore = @import("PackageStore.zig");
const NativeTestRunner = @import("NativeTestRunner.zig");
const TestDiscovery = @import("TestDiscovery.zig");
const TargetModule = @import("Target.zig");
const ToolchainSetup = @import("ToolchainSetup.zig");
const EmbeddedFiles = @import("EmbeddedFiles.zig");
const ShaderAssets = @import("ShaderAssets.zig");
const SelfUpdate = @import("SelfUpdate.zig");

const Io = std.Io;
const Workers = @import("Workers.zig");

const usage =
    \\Usage: silex run [source.sx|directory] [--backend <native|llvm>] [-d|--debug|-r|--release] [-n|--nocache] [--emit-ir]
    \\       silex interpret <source.sx> [-n|--nocache] [--emit-ir]
    \\       silex test <source.sx|directory> [--backend <native|llvm>] [-n|--nocache] [--emit-ir]
    \\       silex compile <source.sx> [--backend <native|llvm>] [--target <target>] [-d|--debug|-r|--release] [-n|--nocache] -o|--output <executable>
    \\       silex install <package|package-directory> [--suite] [--dev] [--target <target>]
    \\       silex check <package-directory>
    \\       silex register <package-directory>
    \\       silex publish <package-directory> [--dry-run]
    \\       silex login [--no-browser]
    \\       silex logout
    \\       silex link <package-directory> [--workspace <directory>] [--target <target>]
    \\       silex unlink <package-name> [--workspace <directory>]
    \\       silex packages
    \\       silex packages resolve [source.sx|project-directory]
    \\       silex setup
    \\       silex update
    \\       silex targets
    \\       silex version
    \\       silex lsp
    \\
    \\Builds and runs Silex programs with the native backend by default on every supported host.
    \\Use --backend llvm to select the qualified LLVM path explicitly. The command also validates and publishes
    \\packages, executes portable IR through the reference interpreter, or serves editor requests.
    \\
;

test {
    _ = Artifacts;
    _ = MachOObject;
    _ = MachOX64;
    _ = MachOX64Object;
    _ = Arm64Object;
    _ = MacOSLink;
    _ = X64Object;
    _ = NativeLink;
    _ = ToolchainSetup;
    _ = EmbeddedFiles;
    _ = ShaderAssets;
    _ = CliProgress;
    _ = CompilationTrace;
    _ = PackageStore;
    _ = PackageRegistry;
    _ = PackageRegistryV2;
    _ = PackageLock;
    _ = PackageRegistration;
    _ = PackagePublication;
    _ = PackagePublishClient;
    _ = GitHubRegistration;
    _ = RegistryLogin;
    _ = SelfUpdate;
    _ = LlvmBackend;
}

pub fn main(init: std.process.Init) u8 {
    CliProgress.configure(init.environ_map);
    defer CliProgress.shutdown();
    return runCli(init) catch |err| {
        std.debug.print("silex: error: {t}\n", .{err});
        return 1;
    };
}

fn runCli(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len == 1 or (args.len == 2 and isHelp(args[1]))) {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    if (args.len == 2 and isVersion(args[1])) return printVersion(init.io);
    if (std.mem.eql(u8, args[1], "run")) return runSource(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "interpret")) return interpretSource(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "test")) return testSource(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "compile")) return compileSource(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "install")) return installPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "check")) return checkPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "register")) return registerPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "publish")) return publishPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "login")) return RegistryLogin.run(init, args[2..], false);
    if (std.mem.eql(u8, args[1], "logout")) return RegistryLogin.run(init, args[2..], true);
    if (std.mem.eql(u8, args[1], "link")) return linkPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "unlink")) return unlinkPackage(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "packages")) return listPackages(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "setup")) return setupToolchain(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "update")) return updateSilex(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "targets")) return listTargets(init, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "version")) {
        if (args.len != 2) {
            std.debug.print("silex: 'version' does not accept arguments\n", .{});
            return 1;
        }
        return printVersion(init.io);
    }
    if (std.mem.eql(u8, args[1], "lsp")) return runLanguageServer(init, args[2..]);
    std.debug.print("silex: unknown command '{s}'\n\n{s}", .{ args[1], usage });
    return 1;
}

fn updateSilex(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    if (args.len != 0) {
        std.debug.print("silex: 'update' does not accept arguments\n", .{});
        return 1;
    }
    var updater = SelfUpdate.Updater.init(allocator, init.gpa, init.io);
    const result = updater.update(init.environ_map) catch |err| switch (err) {
        error.InvalidUpdate => {
            std.debug.print("silex: cannot update: {s}\n", .{updater.diagnostic orelse "invalid update"});
            return 1;
        },
        else => return err,
    };
    if (result == .scheduled) {
        std.debug.print("silex: update scheduled; installation will finish after this process exits\n", .{});
    }
    return 0;
}

fn checkPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parsePackage(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("check", diagnostic);
            return 1;
        },
    };
    var publisher = PackageRegistration.Manager.init(allocator, init.gpa, init.io);
    const result = publisher.check(options.package) catch |err| switch (err) {
        error.InvalidPackageOperation, error.InvalidPackageGraph => {
            std.debug.print("silex: package check failed: {s}\n", .{publisher.diagnostic orelse "invalid package"});
            return 1;
        },
        else => return err,
    };
    std.debug.print(
        "silex: package {s}@{d}.{d}.{d} is valid\n",
        .{ result.name, result.version.major, result.version.minor, result.version.patch },
    );
    return 0;
}

fn registerPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parsePackage(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("register", diagnostic);
            return 1;
        },
    };
    const explicit_registry = init.environ_map.get("SILEX_REGISTRY_SOURCE");
    const registry_root = explicit_registry orelse (try globalRegistryRoot(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot register package: cannot locate the user home directory\n", .{});
        return 1;
    });
    var publisher = PackageRegistration.Manager.init(allocator, init.gpa, init.io);
    const result = if (explicit_registry != null)
        publisher.prepareRegistration(options.package, registry_root)
    else
        publisher.prepareRegistrationManaged(options.package, registry_root);
    const prepared = result catch |err| switch (err) {
        error.InvalidPackageOperation, error.InvalidPackageGraph => {
            std.debug.print("silex: cannot register package: {s}\n", .{publisher.diagnostic orelse "invalid registration"});
            return 1;
        },
        else => return err,
    };
    if (!prepared.registration_required) {
        std.debug.print("silex: package {s} is already registered\n", .{prepared.name});
        return 0;
    }
    if (explicit_registry != null) {
        std.debug.print(
            "silex: prepared registration of {s} for registry review in {s}\n",
            .{ prepared.name, prepared.registration_path },
        );
        return 0;
    }
    const authorization_path = try globalGitHubAuthorizationPath(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot register package: cannot locate the user home directory\n", .{});
        return 1;
    };
    var github = GitHubRegistration.Registrar.init(allocator, init.gpa, init.io);
    const submitted = github.submit(registry_root, authorization_path, prepared, init.environ_map) catch |err| switch (err) {
        error.InvalidRegistration => {
            std.debug.print("silex: cannot register package: {s}\n", .{github.diagnostic orelse "GitHub registration failed"});
            return 1;
        },
        else => return err,
    };
    std.debug.print(
        "silex: submitted registration of {s} for registry review at {s}\n",
        .{ prepared.name, submitted.pull_request_url },
    );
    return 0;
}

fn publishPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parsePublish(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("publish", diagnostic);
            return 1;
        },
    };
    var publication = PackagePublication.Manager.init(allocator, init.io, try globalPackagesRoot(allocator, init.environ_map));
    publication.shadercross_path = try shaderCompilerPath(allocator, init.environ_map);
    const prepared = publication.prepare(options.package, init.gpa) catch |err| switch (err) {
        error.InvalidPackagePublication => {
            std.debug.print("silex: cannot prepare package publication: {s}\n", .{publication.diagnostic orelse "invalid package publication"});
            return 1;
        },
        else => return err,
    };
    if (options.dry_run) {
        std.debug.print(
            "silex: dry run for {s}@{d}.{d}.{d} (nothing uploaded)\n",
            .{ prepared.name, prepared.version.major, prepared.version.minor, prepared.version.patch },
        );
        std.debug.print("silex: would publish this local snapshot: source files {d}, separate artifacts {d}\n", .{ prepared.files.len, prepared.artifacts.len });
        std.debug.print("silex: source files:\n", .{});
        for (prepared.files) |file| {
            std.debug.print("silex:   + {s} ({d} bytes)\n", .{ file.path, file.bytes.len });
        }
        if (prepared.artifacts.len > 0) std.debug.print("silex: separate artifacts:\n", .{});
        for (prepared.artifacts) |artifact| {
            std.debug.print(
                "silex:   + {s}/{s} <- {s} ({d} bytes)\n",
                .{ artifact.target, artifact.name, artifact.path, artifact.bytes.len },
            );
        }
        if (prepared.exclusions.len > 0) std.debug.print("silex: excluded:\n", .{});
        for (prepared.exclusions) |exclusion| {
            std.debug.print("silex:   - {s} ({s})\n", .{ exclusion.path, exclusion.reason });
        }
        if (prepared.repository) |repository| std.debug.print(
            "silex: development repository (author-provided link): {s}\n",
            .{repository},
        );
        std.debug.print("silex: publication sha256 {s} (identifies this exact snapshot)\n", .{prepared.descriptor.digest});
        std.debug.print("silex: no authentication, network request or publication was performed\n", .{});
        return 0;
    }

    const access = RegistryLogin.current(init) catch |err| switch (err) {
        error.RegistryLoginRequired, error.RegistryLoginExpired => {
            std.debug.print("silex: publishing requires a current registry access; run 'silex login'\n", .{});
            return 1;
        },
        else => return err,
    };
    var client: PackagePublishClient.Client = .{
        .allocator = allocator,
        .network_allocator = init.gpa,
        .io = init.io,
        .origin = access.origin,
        .token = access.token,
    };
    const published = client.publish(prepared) catch |err| switch (err) {
        error.InvalidPackagePublication => {
            std.debug.print("silex: cannot publish package: {s}\n", .{client.diagnostic orelse "registry rejected the publication"});
            return 1;
        },
        else => return err,
    };
    std.debug.print(
        "silex: {s} {s}@{d}.{d}.{d} (publication {s}, sha256 {s})\n",
        .{
            if (published.already_published) "already published" else "published",
            prepared.name,
            prepared.version.major,
            prepared.version.minor,
            prepared.version.patch,
            published.id,
            published.digest,
        },
    );
    return 0;
}

fn setupToolchain(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    if (args.len != 0) {
        std.debug.print("silex: 'setup' does not accept arguments\n", .{});
        return 1;
    }
    const host = TargetModule.Target.host() orelse {
        std.debug.print("silex: Shadercross is unavailable for this host\n", .{});
        return 1;
    };
    if (!host.hasNativeEmitter()) {
        std.debug.print("silex: toolchain setup for '{s}' is not implemented yet\n", .{host.name()});
        return 1;
    }
    const root = try globalToolchainRoot(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot locate the user home directory for toolchain setup\n", .{});
        return 1;
    };
    var installer = Artifacts.Installer.init(allocator, init.gpa, init.io);
    var tools: [3]Artifacts.ToolSpec = undefined;
    var tool_count: usize = 0;
    tools[tool_count] = ToolchainSetup.shadercross(host);
    tool_count += 1;
    tools[tool_count] = ToolchainSetup.linker(host);
    tool_count += 1;
    if (ToolchainSetup.llvm(host)) |llvm| {
        tools[tool_count] = llvm;
        tool_count += 1;
    }
    for (tools[0..tool_count]) |tool| {
        const summary = installer.installTool(root, tool) catch |err| switch (err) {
            error.InvalidManifest => {
                std.debug.print(
                    "silex: cannot install {s}: {s}\n",
                    .{ tool.name, installer.diagnostic orelse "invalid toolchain artifact" },
                );
                return 1;
            },
            else => return err,
        };
        if (summary.installed == 0) {
            std.debug.print("silex: {s} is already installed for {s}\n", .{ tool.name, host.name() });
        } else {
            std.debug.print("silex: installed {s} for {s}\n", .{ tool.name, host.name() });
        }
    }
    return 0;
}

fn installPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseInstall(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("install", diagnostic);
            return 1;
        },
    };
    const target = options.target orelse TargetModule.Target.host() orelse {
        std.debug.print("silex: 'install' requires --target on an unrecognized host\n", .{});
        return 1;
    };
    const packages_root = try globalPackagesRoot(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot locate the user home directory for package installation\n", .{});
        return 1;
    };
    var store = PackageStore.Manager.init(allocator, init.gpa, init.io, packages_root);
    var progress = CliProgress.Install.init(init.io);
    defer progress.finish();
    const local_source = if (Io.Dir.cwd().statFile(init.io, options.package_path, .{})) |found|
        found.kind == .directory
    else |_|
        false;
    const selected = try installPackageOperand(
        init,
        allocator,
        &store,
        packages_root,
        options.package_path,
        target,
        options.development,
        options.suite,
        &progress,
    ) orelse return 1;
    const result = selected.result;
    if (!local_source and selected.v2) {
        const project_root = try Io.Dir.cwd().realPathFileAlloc(init.io, ".", allocator);
        const requested_version = try std.fmt.allocPrint(allocator, "{d}.{d}.{d}", .{ result.package.version.major, result.package.version.minor, result.package.version.patch });
        const locked = PackageLock.writeProject(allocator, init.io, project_root, packages_root, .{ .name = result.package.name, .version = requested_version }) catch |err| {
            std.debug.print("silex: package installed, but its project lock could not be written: {t}\n", .{err});
            return 1;
        };
        if (locked) progress.source(.lock, "Silex.lock.json");
    }
    progress.summary();
    std.debug.print("silex: {s} {s}@{d}.{d}.{d} in {s}\n", .{
        if (result.installed) "installed" else "already installed",
        result.package.name,
        result.package.version.major,
        result.package.version.minor,
        result.package.version.patch,
        result.destination,
    });
    return 0;
}

const InstalledOperand = struct { result: PackageStore.InstallResult, v2: bool };

fn installPackageOperand(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    store: *PackageStore.Manager,
    packages_root: []const u8,
    operand: []const u8,
    target: TargetModule.Target,
    development: bool,
    suite: bool,
    progress: *CliProgress.Install,
) !?InstalledOperand {
    var http: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer http.deinit();
    const status = Io.Dir.cwd().statFile(init.io, operand, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
    if (status) |found| {
        if (found.kind != .directory) {
            std.debug.print("silex: package source '{s}' is not a directory\n", .{operand});
            return null;
        }
        if (suite) {
            std.debug.print("silex: '--suite' is available only for registered package names\n", .{});
            return null;
        }
        progress.source(.install, operand);
        const result = store.install(operand, target) catch |err| switch (err) {
            error.InvalidPackageStore => {
                std.debug.print("silex: cannot install package: {s}\n", .{store.diagnostic orelse "invalid package"});
                return null;
            },
            else => return err,
        };
        progress.complete(result.package.name, .{
            .major = result.package.version.major, .minor = result.package.version.minor, .patch = result.package.version.patch,
        }, result.installed);
        if (development and result.package.dev_dependencies.len != 0) {
            progress.source(.registry, "development dependencies");
            if (try publicRegistryOrigin(init)) |origin| {
                var public_registry: PackageRegistryV2.Client = .{
                    .allocator = allocator,
                    .http = &http,
                    .cache_root = try packageRegistryCacheRoot(allocator, packages_root),
                    .io = init.io,
                    .origin = origin,
                    .progress = packageProgressReporter(progress),
                };
                public_registry.installDevelopmentDependencies(
                    result.package.dev_dependencies,
                    Packages.Version.parse(build_options.version) catch unreachable,
                    target,
                    store,
                ) catch |err| switch (err) {
                    error.InvalidRegistry => {
                        std.debug.print("silex: cannot install development dependencies: {s}\n", .{public_registry.diagnostic orelse "invalid v2 registry package"});
                        return null;
                    },
                    else => return err,
                };
                return .{ .result = result, .v2 = false };
            }
            const registry_index = try loadPackageRegistry(init, allocator, packages_root, progress) orelse return null;
            var registry = PackageRegistry.Client.init(
                allocator,
                init.gpa,
                init.io,
                try packageRegistryCacheRoot(allocator, packages_root),
            );
            registry.setProgress(packageProgressReporter(progress));
            registry.installDevelopmentDependencies(
                registry_index,
                result.package.dev_dependencies,
                Packages.Version.parse(build_options.version) catch unreachable,
                target,
                store,
            ) catch |err| switch (err) {
                error.InvalidRegistry => {
                    std.debug.print("silex: cannot install development dependencies: {s}\n", .{registry.diagnostic orelse "invalid registry package"});
                    return null;
                },
                else => return err,
            };
        }
        return .{ .result = result, .v2 = false };
    }
    if (looksLikePath(operand)) {
        std.debug.print("silex: cannot locate package directory '{s}'\n", .{operand});
        return null;
    }

    const request = PackageRegistry.Request.parse(operand) catch {
        std.debug.print("silex: invalid package request '{s}'; expected Name or Name@MAJOR.MINOR.PATCH\n", .{operand});
        return null;
    };
    const cache_root = try packageRegistryCacheRoot(allocator, packages_root);
    progress.source(.registry, request.name);
    const v2_origin = publicRegistryOrigin(init) catch |err| {
        std.debug.print("silex: cannot select public registry protocol: {t}\n", .{err});
        return null;
    };
    if (v2_origin) |origin| {
        var public_registry: PackageRegistryV2.Client = .{
            .allocator = allocator,
            .http = &http,
            .cache_root = cache_root,
            .io = init.io,
            .origin = origin,
            .progress = packageProgressReporter(progress),
        };
        const installed = public_registry.install(
            request,
            Packages.Version.parse(build_options.version) catch unreachable,
            target,
            store,
            .{ .development = development, .suite = suite },
        ) catch |err| switch (err) {
            error.InvalidRegistry => {
                std.debug.print("silex: cannot install package: {s}\n", .{public_registry.diagnostic orelse "invalid v2 registry package"});
                return null;
            },
            else => return err,
        };
        return .{ .result = installed, .v2 = true };
    }
    var registry = PackageRegistry.Client.init(allocator, init.gpa, init.io, cache_root);
    registry.setProgress(packageProgressReporter(progress));
    const location = init.environ_map.get("SILEX_REGISTRY") orelse PackageRegistry.default_location;
    progress.source(.registry, "loading index");
    const registry_index = registry.load(location) catch |err| switch (err) {
        error.InvalidRegistry => {
            std.debug.print("silex: cannot use package registry: {s}\n", .{registry.diagnostic orelse "invalid registry"});
            return null;
        },
        else => return err,
    };
    const installed = registry.install(
        registry_index,
        request,
        Packages.Version.parse(build_options.version) catch unreachable,
        target,
        store,
        .{ .development = development, .suite = suite },
    ) catch |err| switch (err) {
        error.IncompleteSuite => {
            if (!progress.isInteractive()) {
                std.debug.print("silex: cannot install package: {s}\n", .{registry.diagnostic orelse "incomplete package suite"});
            }
            return null;
        },
        error.InvalidRegistry => {
            std.debug.print("silex: cannot install package: {s}\n", .{registry.diagnostic orelse "cannot install registry package"});
            return null;
        },
        else => return err,
    };
    return .{ .result = installed, .v2 = false };
}

const RegistryMode = enum { automatic, public, staging, legacy, invalid };

fn registryMode(environment: *const std.process.Environ.Map) RegistryMode {
    const mode = environment.get("SILEX_REGISTRY_V2") orelse
        return if (environment.get("SILEX_REGISTRY") == null) .automatic else .legacy;
    if (std.mem.eql(u8, mode, "public")) return .public;
    if (std.mem.eql(u8, mode, "test")) return .staging;
    return .invalid;
}

fn publicRegistryOrigin(init: std.process.Init) !?[]const u8 {
    return switch (registryMode(init.environ_map)) {
        .automatic => if (try PackageRegistryV2.available(init.gpa, init.io))
            PackageRegistryV2.public_origin
        else
            null,
        .public => PackageRegistryV2.public_origin,
        .staging => try RegistryLogin.publicTestOrigin(init),
        .legacy => null,
        .invalid => error.InvalidRegistryV2Mode,
    };
}

test "default registry discovers the cutover and explicit modes remain available" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqual(RegistryMode.automatic, registryMode(&environment));
    try environment.put("SILEX_REGISTRY", "https://example.invalid/v1/index.json");
    try std.testing.expectEqual(RegistryMode.legacy, registryMode(&environment));
    try environment.put("SILEX_REGISTRY_V2", "test");
    try std.testing.expectEqual(RegistryMode.staging, registryMode(&environment));
    try environment.put("SILEX_REGISTRY_V2", "public");
    try std.testing.expectEqual(RegistryMode.public, registryMode(&environment));
    try environment.put("SILEX_REGISTRY_V2", "other");
    try std.testing.expectEqual(RegistryMode.invalid, registryMode(&environment));
}

fn packageRegistryCacheRoot(allocator: std.mem.Allocator, packages_root: []const u8) ![]const u8 {
    const silex_root = std.fs.path.dirname(packages_root) orelse return error.InvalidPackageStore;
    return std.fs.path.join(allocator, &.{ silex_root, "cache", "registry" });
}

fn loadPackageRegistry(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    packages_root: []const u8,
    progress: *CliProgress.Install,
) !?PackageRegistry.Registry {
    const cache_root = packageRegistryCacheRoot(allocator, packages_root) catch {
        std.debug.print("silex: invalid user package store\n", .{});
        return null;
    };
    var registry = PackageRegistry.Client.init(allocator, init.gpa, init.io, cache_root);
    const location = init.environ_map.get("SILEX_REGISTRY") orelse PackageRegistry.default_location;
    progress.source(.registry, "loading index");
    return registry.load(location) catch |err| switch (err) {
        error.InvalidRegistry => {
            std.debug.print("silex: cannot use package registry: {s}\n", .{registry.diagnostic orelse "invalid registry"});
            return null;
        },
        else => return err,
    };
}

fn packageProgressReporter(progress: *CliProgress.Install) PackageRegistry.ProgressReporter {
    return .{
        .context = progress,
        .callback = reportPackageProgress,
    };
}

fn reportPackageProgress(context: *anyopaque, event: PackageRegistry.ProgressEvent) void {
    const progress: *CliProgress.Install = @ptrCast(@alignCast(context));
    switch (event) {
        .resolve => |name| progress.package(.resolve, name, null),
        .received => |transfer| progress.received(transfer.bytes, transfer.total),
        .download => |package| progress.download(package.name, package.version.major, package.version.minor, package.version.patch, package.file, package.size),
        .verify => |package| progress.package(.verify, package.name, .{
            .major = package.version.major,
            .minor = package.version.minor,
            .patch = package.version.patch,
        }),
        .extract => |package| progress.package(.extract, package.name, .{
            .major = package.version.major,
            .minor = package.version.minor,
            .patch = package.version.patch,
        }),
        .install => |package| progress.package(.install, package.name, .{
            .major = package.version.major,
            .minor = package.version.minor,
            .patch = package.version.patch,
        }),
        .complete => |package| progress.complete(package.name, .{
            .major = package.version.major,
            .minor = package.version.minor,
            .patch = package.version.patch,
        }, package.installed),
        .failed => |package| progress.failed(
            package.name,
            if (package.version) |version| .{
                .major = version.major,
                .minor = version.minor,
                .patch = version.patch,
            } else null,
            package.diagnostic,
        ),
    }
}

fn looksLikePath(text: []const u8) bool {
    return std.fs.path.isAbsolute(text) or
        std.mem.startsWith(u8, text, ".") or
        std.mem.indexOfAny(u8, text, "/\\") != null;
}

fn linkPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseLink(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("link", diagnostic);
            return 1;
        },
    };
    const packages_root = try globalPackagesRoot(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot locate the user home directory for package links\n", .{});
        return 1;
    };
    const target = options.target orelse TargetModule.Target.host() orelse {
        std.debug.print("silex: 'link' requires --target on an unrecognized host\n", .{});
        return 1;
    };
    var store = PackageStore.Manager.init(allocator, init.gpa, init.io, packages_root);
    const result = (if (options.workspace) |workspace|
        store.linkWorkspace(options.package_path, workspace, target)
    else
        store.link(options.package_path, target)) catch |err| switch (err) {
        error.InvalidPackageStore => {
            std.debug.print("silex: cannot link package: {s}\n", .{store.diagnostic orelse "invalid package"});
            return 1;
        },
        else => return err,
    };
    std.debug.print("silex: linked {s}@{d}.{d}.{d} to {s}{s}\n", .{
        result.package.name,
        result.package.version.major,
        result.package.version.minor,
        result.package.version.patch,
        result.source,
        if (options.workspace != null) " for this workspace" else "",
    });
    return 0;
}

fn unlinkPackage(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseUnlink(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("unlink", diagnostic);
            return 1;
        },
    };
    const packages_root = try globalPackagesRoot(allocator, init.environ_map) orelse {
        std.debug.print("silex: cannot locate the user home directory for package links\n", .{});
        return 1;
    };
    var store = PackageStore.Manager.init(allocator, init.gpa, init.io, packages_root);
    const removed = (if (options.workspace) |workspace|
        store.unlinkWorkspace(options.package, workspace)
    else
        store.unlink(options.package)) catch |err| switch (err) {
        error.InvalidPackageStore => {
            std.debug.print("silex: cannot unlink package: {s}\n", .{store.diagnostic orelse "invalid package name"});
            return 1;
        },
        else => return err,
    };
    if (!removed) {
        std.debug.print("silex: package '{s}' is not linked\n", .{options.package});
        return 1;
    }
    std.debug.print("silex: unlinked {s}\n", .{options.package});
    return 0;
}

fn listPackages(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parsePackages(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("packages", diagnostic);
            return 1;
        },
    };
    return switch (options.action) {
        .inventory => listAvailablePackages(init, allocator),
        .resolve => |project_path| listResolvedPackages(init, allocator, project_path),
    };
}

const AvailablePackage = struct {
    name: []const u8,
    version: []const u8,
    parsed_version: Packages.Version,
    origin: Packages.Origin,
    source: []const u8,
};

fn listAvailablePackages(init: std.process.Init, allocator: std.mem.Allocator) !u8 {
    const packages_root = try globalPackagesRoot(allocator, init.environ_map) orelse {
        try Io.File.stdout().writeStreamingAll(init.io, "No global packages available.\n");
        return 0;
    };
    var available: std.ArrayList(AvailablePackage) = .empty;
    try appendUserLinks(allocator, init.io, packages_root, &available);
    try appendInstalledPackages(allocator, init.io, packages_root, &available);
    std.mem.sort(AvailablePackage, available.items, {}, availablePackageLessThan);

    var output: std.ArrayList(u8) = .empty;
    for (available.items) |package| try output.appendSlice(
        allocator,
        try std.fmt.allocPrint(allocator, "{s} {s} {s} {s}\n", .{
            package.name,
            package.version,
            package.origin.label(),
            package.source,
        }),
    );
    if (output.items.len == 0) try output.appendSlice(allocator, "No global packages available.\n");
    try Io.File.stdout().writeStreamingAll(init.io, output.items);
    return 0;
}

fn appendUserLinks(
    allocator: std.mem.Allocator,
    io: Io,
    packages_root: []const u8,
    available: *std.ArrayList(AvailablePackage),
) !void {
    const silex_root = std.fs.path.dirname(packages_root) orelse return;
    const links_root = try std.fs.path.join(allocator, &.{ silex_root, "links" });
    var directory = Io.Dir.cwd().openDir(io, links_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |other| return other,
    };
    defer directory.close(io);
    const Link = struct { path: []const u8 };
    const Identity = struct { name: ?[]const u8 = null, version: ?[]const u8 = null };
    var iterator = directory.iterateAssumeFirstIteration();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const name = entry.name[0 .. entry.name.len - ".json".len];
        const link_path = try std.fs.path.join(allocator, &.{ links_root, entry.name });
        const link_source = Io.Dir.cwd().readFileAlloc(io, link_path, allocator, .limited(64 * 1024)) catch continue;
        const link = std.json.parseFromSliceLeaky(Link, allocator, link_source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        }) catch continue;
        const manifest_path = try std.fs.path.join(allocator, &.{ link.path, "Package.json" });
        const manifest_source = Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .limited(1024 * 1024)) catch continue;
        const identity = std.json.parseFromSliceLeaky(Identity, allocator, manifest_source, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch continue;
        const version = identity.version orelse continue;
        if (identity.name) |manifest_name| if (!std.mem.eql(u8, manifest_name, name)) continue;
        const parsed_version = Packages.Version.parse(version) catch continue;
        try available.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .version = version,
            .parsed_version = parsed_version,
            .origin = .user_link,
            .source = link.path,
        });
    }
}

fn appendInstalledPackages(
    allocator: std.mem.Allocator,
    io: Io,
    packages_root: []const u8,
    available: *std.ArrayList(AvailablePackage),
) !void {
    var directory = Io.Dir.cwd().openDir(io, packages_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |other| return other,
    };
    defer directory.close(io);
    var iterator = directory.iterateAssumeFirstIteration();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const separator = std.mem.lastIndexOfScalar(u8, entry.name, '@') orelse continue;
        if (separator == 0 or separator + 1 == entry.name.len) continue;
        const name = entry.name[0..separator];
        const version = entry.name[separator + 1 ..];
        const parsed_version = Packages.Version.parse(version) catch continue;
        try available.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .version = try allocator.dupe(u8, version),
            .parsed_version = parsed_version,
            .origin = .installed,
            .source = try std.fs.path.join(allocator, &.{ packages_root, entry.name }),
        });
    }
}

fn availablePackageLessThan(_: void, left: AvailablePackage, right: AvailablePackage) bool {
    const name_order = std.mem.order(u8, left.name, right.name);
    if (name_order != .eq) return name_order == .lt;
    if (left.origin != right.origin) return left.origin == .user_link;
    return left.parsed_version.order(right.parsed_version) == .gt;
}

fn listResolvedPackages(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    project_path: []const u8,
) !u8 {
    const canonical = Io.Dir.cwd().realPathFileAlloc(init.io, project_path, allocator) catch |err| {
        std.debug.print("silex: cannot locate project path '{s}': {t}\n", .{ project_path, err });
        return 1;
    };
    const input_stat = Io.Dir.cwd().statFile(init.io, canonical, .{}) catch |err| {
        std.debug.print("silex: cannot inspect project path '{s}': {t}\n", .{ project_path, err });
        return 1;
    };
    const input = if (input_stat.kind == .directory)
        try std.fs.path.join(allocator, &.{ canonical, "__packages__.sx" })
    else
        canonical;
    const project_root = try ProjectPaths.findRoot(allocator, init.io, input);
    var resolver = Packages.Resolver.initForTarget(
        allocator,
        init.io,
        try globalPackagesRoot(allocator, init.environ_map),
        TargetModule.Target.host() orelse .macos_arm64,
    );
    resolver.enableDevelopmentDependencies();
    const graph = resolver.resolve(project_root) catch |err| switch (err) {
        error.InvalidPackageGraph => {
            std.debug.print("silex: cannot resolve packages: {s}\n", .{resolver.diagnostic orelse "invalid package graph"});
            return 1;
        },
        else => return err,
    };
    var output: std.ArrayList(u8) = .empty;
    for (graph.packages[1..]) |package| {
        const version = package.version.?;
        try output.appendSlice(
            allocator,
            try std.fmt.allocPrint(allocator, "{s} {d}.{d}.{d} {s} {s}\n", .{
                package.name.?,
                version.major,
                version.minor,
                version.patch,
                package.origin.label(),
                package.root,
            }),
        );
    }
    if (output.items.len == 0) try output.appendSlice(allocator, "No packages resolved.\n");
    try Io.File.stdout().writeStreamingAll(init.io, output.items);
    return 0;
}

fn testSource(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseTest(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("test", diagnostic);
            return 1;
        },
    };
    if (options.backend == .llvm) return testSourceLlvm(init, allocator, options);
    if (options.cache) {
        CompilationCache.maintain(allocator, init.io, compilationWorkerCount(init.environ_map, Lower.parallel_function_threshold));
    }
    defer if (options.cache) CompilationCache.maintainAfterMutation(allocator, init.io);
    const target = TargetModule.Target.host() orelse {
        std.debug.print("silex: 'test' requires a recognized host target\n", .{});
        return 1;
    };
    const input_stat = Io.Dir.cwd().statFile(init.io, options.source_path, .{}) catch |err| {
        std.debug.print("silex: cannot inspect test path '{s}': {t}\n", .{ options.source_path, err });
        return 1;
    };
    const directory_input = input_stat.kind == .directory;
    const sources = TestDiscovery.sources(allocator, init.io, options.source_path, target) catch |err| switch (err) {
        error.InvalidTestPath => {
            std.debug.print("silex: test path must be a .sx source file or a directory\n", .{});
            return 1;
        },
        else => return err,
    };
    const packages_root = try globalPackagesRoot(allocator, init.environ_map);
    const linker_path = try nativeLinkerPath(allocator, init.io, init.environ_map, target);
    const native_target = target.eql(.macos_arm64) or target.eql(.macos_x64) or
        target.eql(.linux_arm64) or target.eql(.linux_x64) or
        target.eql(.windows_arm64) or target.eql(.windows_x64);
    var passed: usize = 0;
    var failed: usize = 0;
    var source_errors: usize = 0;
    for (sources) |source_path| {
        var source_arena = std.heap.ArenaAllocator.init(init.gpa);
        defer source_arena.deinit();
        const source_allocator = source_arena.allocator();
        var compiler = Project.Compiler.initWithPackagesAndCache(source_allocator, init.io, packages_root, options.cache);
        configureUserPackageDiscovery(&compiler, init.environ_map);
        compiler.target = target;
        try configureShaderCompiler(&compiler, source_allocator, init.environ_map);
        const compilation = compiler.compileTests(source_path) catch |err| switch (err) {
            error.InvalidSource => {
                printSourceDiagnostic(compiler, source_path);
                source_errors += 1;
                continue;
            },
            else => {
                std.debug.print("silex: cannot compile tests in '{s}': {t}\n", .{ source_path, err });
                source_errors += 1;
                continue;
            },
        };
        if (options.emit_ir) {
            try Io.File.stdout().writeStreamingAll(init.io, try Ir.writeText(source_allocator, compilation.ir));
        }
        const native_program = if (native_target) native: {
            const roots = try source_allocator.alloc(Ir.FunctionId, compilation.tests.len);
            for (compilation.tests, 0..) |case, index| roots[index] = case.function;
            break :native NativeTestRunner.lowerSelected(
                source_allocator,
                init.io,
                compilation.ir,
                compilation.boundaries,
                roots,
                options.cache,
            ) catch |err| native_error: {
                std.debug.print("silex: native test backend cannot lower '{s}': {t}\n", .{ source_path, err });
                source_errors += 1;
                break :native_error null;
            };
        } else null;
        if (native_target and native_program == null) continue;
        const boundary_providers = try requiredBoundaryProviders(
            source_allocator,
            compilation.boundaries,
            compilation.packages,
        );
        if (native_program == null) {
            var executable = true;
            for (compilation.boundaries) |boundary| {
                if (Interpreter.supportsBoundary(boundary)) continue;
                std.debug.print(
                    "silex: '{s}' cannot execute foreign function '{s}' from '{s}'\n",
                    .{ source_path, boundary.source_name, boundary.provider },
                );
                executable = false;
                break;
            }
            if (!executable) {
                source_errors += 1;
                continue;
            }
        }

        const display_path = if (directory_input) relativeTestPath(options.source_path, source_path) else source_path;
        for (compilation.tests) |case| {
            const case_name = case.name orelse try std.fmt.allocPrint(source_allocator, "test at line {d}", .{case.position.line});
            const label = if (directory_input)
                try std.fmt.allocPrint(source_allocator, "{s} :: {s}", .{ display_path, case_name })
            else
                case_name;
            const succeeded = if (native_program) |native| succeeded: {
                const function = native.function(case.function) orelse {
                    failed += 1;
                    std.debug.print("silex: native test entry '{s}' was not retained\n", .{label});
                    try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(source_allocator, "FAILED - {s}\n", .{label}));
                    continue;
                };
                const execution = NativeTestRunner.execute(
                    source_allocator,
                    init.io,
                    target,
                    linker_path,
                    native.program,
                    function,
                    source_path,
                    compilation.files,
                    boundary_providers,
                    options.cache,
                ) catch |err| {
                    failed += 1;
                    std.debug.print("silex: cannot execute native test '{s}': {t}\n", .{ label, err });
                    try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(source_allocator, "FAILED - {s}\n", .{label}));
                    continue;
                };
                try Io.File.stdout().writeStreamingAll(init.io, execution.result.stdout);
                try Io.File.stderr().writeStreamingAll(init.io, execution.result.stderr);
                break :succeeded switch (execution.result.term) {
                    .exited => |code| exited: {
                        if (code != 0) {
                            std.debug.print("silex: native test '{s}' exited with code {d}\n", .{ label, code });
                        }
                        break :exited code == 0;
                    },
                    .signal => |signal| signaled: {
                        const diagnostic = try NativeTermination.testDiagnostic(
                            source_allocator,
                            @intFromEnum(signal),
                            label,
                            source_path,
                            execution.executable,
                        );
                        std.debug.print("{s}", .{diagnostic});
                        break :signaled false;
                    },
                    .stopped => |signal| stopped: {
                        const description = try NativeTermination.stoppedDescription(
                            source_allocator,
                            @intFromEnum(signal),
                        );
                        std.debug.print("silex: native test '{s}' stopped by {s}\n", .{ label, description });
                        break :stopped false;
                    },
                    .unknown => |status| unknown: {
                        std.debug.print("silex: native test '{s}' terminated with unknown status {d}\n", .{ label, status });
                        break :unknown false;
                    },
                };
            } else succeeded: {
                const result = Interpreter.runFunctionCaptureWithBoundaries(
                    source_allocator,
                    init.io,
                    compilation.ir,
                    case.function,
                    compilation.boundaries,
                ) catch |err| {
                    failed += 1;
                    std.debug.print("silex: test runtime error in '{s}': {t}\n", .{ label, err });
                    try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(source_allocator, "FAILED - {s}\n", .{label}));
                    continue;
                };
                try Io.File.stdout().writeStreamingAll(init.io, result.stdout);
                try Io.File.stderr().writeStreamingAll(init.io, result.stderr);
                break :succeeded result.exit_code == 0;
            };
            const status = if (succeeded) status: {
                passed += 1;
                break :status "ok";
            } else status: {
                failed += 1;
                break :status "FAILED";
            };
            try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(source_allocator, "{s} - {s}\n", .{ status, label }));
        }
    }
    const summary = if (directory_input)
        try std.fmt.allocPrint(allocator, "{d} passed; {d} failed in {d} files", .{ passed, failed, sources.len })
    else
        try std.fmt.allocPrint(allocator, "{d} passed; {d} failed", .{ passed, failed });
    const line = if (source_errors == 0)
        try std.fmt.allocPrint(allocator, "{s}\n", .{summary})
    else
        try std.fmt.allocPrint(allocator, "{s}; {d} source errors\n", .{ summary, source_errors });
    try Io.File.stdout().writeStreamingAll(init.io, line);
    return if (failed == 0 and source_errors == 0) 0 else 1;
}

fn testSourceLlvm(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    options: Cli.TestOptions,
) !u8 {
    const target = TargetModule.Target.host() orelse {
        std.debug.print("silex: 'test --backend llvm' requires a recognized host target\n", .{});
        return 1;
    };
    if (!target.eql(.macos_arm64)) {
        std.debug.print(
            "silex: LLVM backend {s} tests are currently available only on macos-arm64\n",
            .{LlvmBackend.version},
        );
        return 1;
    }
    const tools = try LlvmBackend.resolveTools(init, allocator) orelse return 1;
    if (options.cache) {
        CompilationCache.maintain(allocator, init.io, compilationWorkerCount(init.environ_map, Lower.parallel_function_threshold));
    }
    defer if (options.cache) CompilationCache.maintainAfterMutation(allocator, init.io);
    const input_stat = Io.Dir.cwd().statFile(init.io, options.source_path, .{}) catch |err| {
        std.debug.print("silex: cannot inspect test path '{s}': {t}\n", .{ options.source_path, err });
        return 1;
    };
    const directory_input = input_stat.kind == .directory;
    const sources = TestDiscovery.sources(allocator, init.io, options.source_path, target) catch |err| switch (err) {
        error.InvalidTestPath => {
            std.debug.print("silex: test path must be a .sx source file or a directory\n", .{});
            return 1;
        },
        else => return err,
    };
    const packages_root = try globalPackagesRoot(allocator, init.environ_map);
    const linker_path = try nativeLinkerPath(allocator, init.io, init.environ_map, target);
    var passed: usize = 0;
    var failed: usize = 0;
    var source_errors: usize = 0;
    for (sources) |source_path| {
        var source_arena = std.heap.ArenaAllocator.init(init.gpa);
        defer source_arena.deinit();
        const source_allocator = source_arena.allocator();
        var compiler = Project.Compiler.initWithPackagesAndCache(source_allocator, init.io, packages_root, options.cache);
        configureUserPackageDiscovery(&compiler, init.environ_map);
        compiler.target = target;
        try configureShaderCompiler(&compiler, source_allocator, init.environ_map);
        const compilation = compiler.compileTests(source_path) catch |err| switch (err) {
            error.InvalidSource => {
                printSourceDiagnostic(compiler, source_path);
                source_errors += 1;
                continue;
            },
            else => {
                std.debug.print("silex: cannot compile tests in '{s}': {t}\n", .{ source_path, err });
                source_errors += 1;
                continue;
            },
        };
        if (options.emit_ir) {
            try Io.File.stdout().writeStreamingAll(init.io, try Ir.writeText(source_allocator, compilation.ir));
        }
        const boundary_providers = try requiredBoundaryProviders(
            source_allocator,
            compilation.boundaries,
            compilation.packages,
        );
        const display_path = if (directory_input) relativeTestPath(options.source_path, source_path) else source_path;
        for (compilation.tests) |case| {
            // The composed source outlives every case; scoped IR, LLVM emission
            // and process output belong only to the current test invocation.
            var case_arena = std.heap.ArenaAllocator.init(init.gpa);
            defer case_arena.deinit();
            const case_allocator = case_arena.allocator();
            const case_name = case.name orelse try std.fmt.allocPrint(case_allocator, "test at line {d}", .{case.position.line});
            const label = if (directory_input)
                try std.fmt.allocPrint(case_allocator, "{s} :: {s}", .{ display_path, case_name })
            else
                case_name;
            const scope = ProgramScope.close(case_allocator, compilation.ir, &.{case.function}) catch |err| {
                failed += 1;
                std.debug.print("silex: LLVM test backend cannot close '{s}': {t}\n", .{ label, err });
                try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "FAILED - {s}\n", .{label}));
                continue;
            };
            const entry = scope.function(case.function) orelse {
                failed += 1;
                std.debug.print("silex: LLVM test entry '{s}' was not retained\n", .{label});
                try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "FAILED - {s}\n", .{label}));
                continue;
            };
            ReleaseVerifier.verify(case_allocator, scope.program) catch |err| {
                failed += 1;
                std.debug.print("silex: LLVM test backend rejected '{s}': {t}\n", .{ label, err });
                try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "FAILED - {s}\n", .{label}));
                continue;
            };
            const function_text = try std.fmt.allocPrint(case_allocator, "{d}", .{case.function});
            const variant = try std.fmt.allocPrint(
                case_allocator,
                "llvm:{s}:{s}:{s}:{s}:{s}:{s}:debug:{s}:{s}",
                .{ build_options.version, LlvmBackend.version, tools.opt, tools.llc, tools.cpu, target.name(), source_path, function_text },
            );
            const digest = if (options.cache)
                CompilationCache.backendKey(
                    case_allocator,
                    init.io,
                    compilation.cache_files,
                    boundary_providers,
                    "llvm-test-v1",
                    variant,
                ) catch CompilationCache.artifactKey("llvm-test", &.{ variant, label })
            else
                CompilationCache.artifactKey("llvm-test", &.{ variant, label });
            const executable = try llvmTestArtifactPath(case_allocator, source_path, target, digest);
            if (shouldBuildLlvmTest(options.cache, fileExists(init.io, executable))) {
                const built = try LlvmBackend.buildExecutable(
                    init,
                    case_allocator,
                    .{
                        .tools = tools,
                        .target = target,
                        .linker_path = linker_path,
                        .program = scope.program,
                        .boundaries = compilation.boundaries,
                        .providers = boundary_providers,
                        .mode = .debug,
                        .output_path = executable,
                        .entry_function = entry,
                        .cache = options.cache,
                    },
                );
                if (!built) {
                    failed += 1;
                    try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "FAILED - {s}\n", .{label}));
                    continue;
                }
            }
            const result = std.process.run(case_allocator, init.io, .{ .argv = &.{executable} }) catch |err| {
                failed += 1;
                std.debug.print("silex: cannot execute LLVM test '{s}': {t}\n", .{ label, err });
                try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "FAILED - {s}\n", .{label}));
                continue;
            };
            try Io.File.stdout().writeStreamingAll(init.io, result.stdout);
            try Io.File.stderr().writeStreamingAll(init.io, result.stderr);
            const succeeded = exitCode(result.term) == 0;
            if (!succeeded) std.debug.print("silex: LLVM test '{s}' terminated abnormally\n", .{label});
            if (!options.cache and succeeded) Io.Dir.cwd().deleteFile(init.io, executable) catch {};
            const status = if (succeeded) status: {
                passed += 1;
                break :status "ok";
            } else status: {
                failed += 1;
                break :status "FAILED";
            };
            try Io.File.stdout().writeStreamingAll(init.io, try std.fmt.allocPrint(case_allocator, "{s} - {s}\n", .{ status, label }));
        }
    }
    const summary = if (directory_input)
        try std.fmt.allocPrint(allocator, "{d} passed; {d} failed in {d} files", .{ passed, failed, sources.len })
    else
        try std.fmt.allocPrint(allocator, "{d} passed; {d} failed", .{ passed, failed });
    const line = if (source_errors == 0)
        try std.fmt.allocPrint(allocator, "{s}\n", .{summary})
    else
        try std.fmt.allocPrint(allocator, "{s}; {d} source errors\n", .{ summary, source_errors });
    try Io.File.stdout().writeStreamingAll(init.io, line);
    return if (failed == 0 and source_errors == 0) 0 else 1;
}

fn llvmTestArtifactPath(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    target: TargetModule.Target,
    digest: [32]u8,
) ![]const u8 {
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(
        allocator,
        ".silex/test/{s}-llvm-{s}{s}",
        .{ std.fs.path.stem(source_path), hex[0..16], target.executableExtension() },
    );
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn shouldBuildLlvmTest(cache_enabled: bool, artifact_exists: bool) bool {
    return !cache_enabled or !artifact_exists;
}

test "LLVM tests rebuild existing artifacts when the cache is disabled" {
    try std.testing.expect(shouldBuildLlvmTest(false, true));
    try std.testing.expect(shouldBuildLlvmTest(false, false));
    try std.testing.expect(!shouldBuildLlvmTest(true, true));
    try std.testing.expect(shouldBuildLlvmTest(true, false));
}

fn relativeTestPath(root: []const u8, path: []const u8) []const u8 {
    if (std.mem.eql(u8, root, ".")) return path;
    var prefix_len = root.len;
    while (prefix_len != 0 and (root[prefix_len - 1] == '/' or root[prefix_len - 1] == '\\')) prefix_len -= 1;
    if (path.len > prefix_len and std.mem.startsWith(u8, path, root[0..prefix_len]) and
        (path[prefix_len] == '/' or path[prefix_len] == '\\'))
    {
        return path[prefix_len + 1 ..];
    }
    return path;
}

fn listTargets(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    if (args.len != 0) {
        std.debug.print("silex: 'targets' does not accept arguments\n", .{});
        return 1;
    }
    const host = TargetModule.Target.host();
    for (TargetModule.Target.recognized) |target| {
        const line = if (host) |selected|
            if (selected.eql(target))
                try std.fmt.allocPrint(allocator, "{s} (host)\n", .{target.name()})
            else
                try std.fmt.allocPrint(allocator, "{s}\n", .{target.name()})
        else
            try std.fmt.allocPrint(allocator, "{s}\n", .{target.name()});
        try Io.File.stdout().writeStreamingAll(init.io, line);
    }
    return 0;
}

fn runLanguageServer(init: std.process.Init, args: []const []const u8) !u8 {
    if (args.len != 0) {
        std.debug.print("silex: 'lsp' does not accept arguments\n", .{});
        return 1;
    }
    var server = Lsp.Server.initWithPackages(
        init.gpa,
        init.io,
        try globalPackagesRoot(init.arena.allocator(), init.environ_map),
    );
    defer server.deinit();
    try server.run();
    return 0;
}

fn runSource(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseRun(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("run", diagnostic);
            return 1;
        },
    };
    const source_path = switch (try RunEntryDiscovery.resolve(allocator, init.io, options.source_path)) {
        .source => |source| source,
        .no_entry => {
            std.debug.print(
                "silex: cannot run directory '{s}': no direct .sx source declares a top-level 'main' function\n",
                .{options.source_path},
            );
            return 1;
        },
        .ambiguous => |candidates| {
            std.debug.print(
                "silex: cannot choose an entry source in directory '{s}'; multiple direct .sx sources declare 'main':\n",
                .{options.source_path},
            );
            for (candidates) |candidate| std.debug.print("  {s}\n", .{candidate});
            std.debug.print("silex: pass one source file explicitly\n", .{});
            return 1;
        },
        .invalid_path => {
            std.debug.print(
                "silex: run path '{s}' must be a source file or directory\n",
                .{options.source_path},
            );
            return 1;
        },
    };
    const target = TargetModule.Target.host() orelse {
        std.debug.print("silex: 'run' requires a recognized host target\n", .{});
        return 1;
    };
    const startup = prepareCompilation(init, allocator, options.cache, source_path, target);
    var resolved_options = options;
    resolved_options.source_path = source_path;
    const output_path = try runArtifactPath(allocator, resolved_options, target);
    const compile_options: Cli.CompileOptions = .{
        .source_path = source_path,
        .output_path = output_path,
        .mode = options.mode,
        .cache = options.cache,
        .target = target,
        .backend = options.backend,
    };
    const status = switch (options.backend) {
        .native => try compileNativeOptions(init, allocator, compile_options, options.emit_ir, .run, startup),
        .llvm => try compileLlvmOptions(init, allocator, compile_options, options.emit_ir, .run, startup),
    };
    if (status != 0) return status;
    var progress = CliProgress.Build.init(init.io);
    defer progress.finish();
    progress.source(.run, source_path);
    progress.finish();
    CliProgress.shutdown();
    return executeCompiled(init, allocator, output_path, source_path, options.mode, options.backend);
}

fn interpretSource(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseInterpret(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("interpret", diagnostic);
            return 1;
        },
    };

    const target = TargetModule.Target.host() orelse {
        std.debug.print("silex: 'interpret' requires a recognized host target\n", .{});
        return 1;
    };
    if (options.cache) CompilationCache.maintain(allocator, init.io, compilationWorkerCount(init.environ_map, Lower.parallel_function_threshold));
    defer if (options.cache) CompilationCache.maintainAfterMutation(allocator, init.io);
    var boundaries: []const Boundary.Function = &.{};
    const cached_ir = if (options.cache) CompilationCache.loadIr(allocator, init.io, options.source_path, target.name()) else null;
    const portable_ir = if (cached_ir) |cached| if (containsBoundaryCall(cached)) null else cached else null;
    const program = portable_ir orelse program: {
        var compiler = Project.Compiler.initWithPackagesAndCache(
            allocator,
            init.io,
            try globalPackagesRoot(allocator, init.environ_map),
            options.cache,
        );
        configureUserPackageDiscovery(&compiler, init.environ_map);
        compiler.target = target;
        try configureShaderCompiler(&compiler, allocator, init.environ_map);
        const compilation = compiler.compile(options.source_path) catch |err| switch (err) {
            error.InvalidSource => {
                printSourceDiagnostic(compiler, options.source_path);
                return 1;
            },
            else => return err,
        };
        boundaries = compilation.boundaries;
        // Portable IR deliberately omits provider metadata. Recompile programs
        // with boundaries until the cache owns that complete contract.
        if (options.cache and boundaries.len == 0) CompilationCache.storeIr(
            allocator,
            init.io,
            options.source_path,
            target.name(),
            compilation.cache_files,
            compilation.ir,
        );
        break :program compilation.ir;
    };

    if (options.emit_ir) {
        const text = try Ir.writeText(allocator, program);
        try Io.File.stdout().writeStreamingAll(init.io, text);
    }
    if (try InterpreterCapabilities.firstUnsupported(allocator, program, boundaries)) |boundary| {
        std.debug.print(
            "silex: 'interpret' cannot execute foreign function '{s}' from '{s}'; use 'silex run' for this platform boundary\n",
            .{ boundary.source_name, boundary.provider },
        );
        return 1;
    }
    const result = Interpreter.runCaptureWithBoundaries(allocator, init.io, program, boundaries) catch |err| {
        std.debug.print("silex: runtime error: {t}\n", .{err});
        return 1;
    };
    try Io.File.stdout().writeStreamingAll(init.io, result.stdout);
    try Io.File.stderr().writeStreamingAll(init.io, result.stderr);
    return result.exit_code;
}

fn containsBoundaryCall(program: Ir.Program) bool {
    for (program.functions) |function| {
        for (function.blocks) |block| {
            for (block.instructions) |instruction| switch (instruction) {
                .boundary_call, .boundary_indirect_call => return true,
                else => {},
            };
        }
    }
    return false;
}

fn compileSource(init: std.process.Init, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const options = switch (Cli.parseCompile(args)) {
        .options => |options| options,
        .diagnostic => |diagnostic| {
            printCliDiagnostic("compile", diagnostic);
            return 1;
        },
    };
    const startup = prepareCompilation(init, allocator, options.cache, options.source_path, options.target orelse TargetModule.Target.host());
    return switch (options.backend) {
        .native => compileNativeOptions(init, allocator, options, false, .compile, startup),
        .llvm => compileLlvmOptions(init, allocator, options, false, .compile, startup),
    };
}

// A small sample of previously loaded sources can reject an obsolete
// snapshot cheaply. It never authorizes reuse, even if every byte matches.
fn observedSources(compiler: *const Project.Compiler, storage: []CompilationCache.Observation) []const CompilationCache.Observation {
    var count: usize = 0;
    for (compiler.units, compiler.index.providers) |unit, provider| {
        if (unit.state != .loaded or provider.owner != 0) continue;
        const source = unit.source orelse continue;
        storage[count] = CompilationCache.Observation.init(provider.path, source);
        count += 1;
        if (count == storage.len) break;
    }
    return storage[0..count];
}

fn publishFrontend(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_path: []const u8,
    target_name: []const u8,
    backend: []const u8,
    compiler: *const Project.Compiler,
    compilation: *const Project.Compilation,
    providers: []const Packages.BoundaryProvider,
    pending: *CompilationCache.PendingSources,
) void {
    const discovery = pending.discovery_digest orelse CompilationCache.discoveryKey(compilation.packages, compiler.index);
    pending.discovery_digest = discovery;
    var observations: [8]CompilationCache.Observation = undefined;
    const state = std.json.Stringify.valueAlloc(allocator, CompilationCache.BackendState{
        .files = compilation.files,
        .providers = providers,
        .discovery = discovery,
        .observations = observedSources(compiler, &observations),
    }, .{}) catch null;
    const ir = if (compilation.boundaries.len == 0)
        CompilationCache.PreparedIr.init(allocator, compilation.cache_files, compilation.ir)
    else
        null;
    pending.verify(compilation.files, compiler.units);
    if (pending.inconsistent) return;
    if (compiler.trace) |trace| trace.metrics.input_digests_reused = if (pending.accepted) pending.digests.len else 0;
    if (ir) |prepared| prepared.publish(allocator, io, source_path, target_name);
    if (state) |payload| CompilationCache.storeBackendState(allocator, io, source_path, target_name, backend, payload);
}

const CompilationStartup = struct {
    graph: ?Packages.Graph = null,
    started: ?Io.Timestamp = null,
    resolution_ns: u64 = 0,

    fn pendingSources(self: CompilationStartup, trace: *CompilationTrace.Reporter) CompilationCache.PendingSources {
        if (self.started) |started| {
            trace.started = started;
            trace.record(.package_resolution, self.resolution_ns);
        }
        return .{ .resolved_graph = self.graph };
    }
};

fn prepareCompilation(init: std.process.Init, allocator: std.mem.Allocator, cache: bool, source_path: []const u8, target: ?TargetModule.Target) CompilationStartup {
    if (!cache) return .{};
    const budget = inputBudget(init.environ_map);
    defer CompilationCache.maintain(allocator, init.io, @min(budget, Workers.max_count));
    // Keep at least one lane for the resolver. It reads only project and
    // package inputs, never the generated cache or the compiler identity.
    if (budget <= Workers.max_count or target == null or !std.mem.endsWith(u8, source_path, ".sx")) return .{};
    const started = Io.Clock.awake.now(init.io);
    const thread = std.Thread.spawn(.{ .stack_size = Workers.stack_bytes }, CompilationCache.precomputeIdentity, .{ init.io, Workers.max_count }) catch return .{};
    defer thread.join();
    // A speculative failure leaves diagnostics to the regular frontend.
    const packages_root = globalPackagesRoot(allocator, init.environ_map) catch return .{};
    const graph = resolveCompilationGraph(init, allocator, source_path, target.?, packages_root) orelse return .{};
    return .{ .graph = graph, .started = started, .resolution_ns = @intCast(@max(0, started.durationTo(Io.Clock.awake.now(init.io)).toNanoseconds())) };
}

fn resolveCompilationGraph(init: std.process.Init, allocator: std.mem.Allocator, source_path: []const u8, target: TargetModule.Target, packages_root: ?[]const u8) ?Packages.Graph {
    var resolver = Packages.Resolver.initForTarget(allocator, init.io, packages_root, target);
    if (init.environ_map.get("SILEX_USER_PACKAGE_ALLOWLIST")) |allowlist| resolver.restrictUserPackages(allowlist);
    resolver.enableDevelopmentDependencies();
    const source_root = ProjectPaths.findRoot(allocator, init.io, source_path) catch return null;
    return resolver.resolve(source_root) catch null;
}

fn validatedBackendState(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    options: Cli.CompileOptions,
    target: TargetModule.Target,
    backend: []const u8,
    pending: *CompilationCache.PendingSources,
) ?CompilationCache.BackendState {
    const state = CompilationCache.loadBackendState(allocator, init.io, options.source_path, target.name(), backend) orelse return null;
    // A changed source rules out an exact hit. Its previous sibling paths
    // are a read-ahead hint while the frontend resolves the current graph.
    for (state.observations) |observation| if (!observation.unchanged(init.io)) {
        pending.start(allocator, init.io, state.files, inputBudget(init.environ_map));
        return null;
    };
    // Source bytes alone cannot detect a package being relinked, installed,
    // removed or excluded by the package-discovery configuration.
    const packages_root = globalPackagesRoot(allocator, init.environ_map) catch return null;
    const graph = pending.resolved_graph orelse resolveCompilationGraph(init, allocator, options.source_path, target, packages_root) orelse return null;
    var compiler = Project.Compiler.initWithPackagesAndCache(allocator, init.io, packages_root, false);
    compiler.target = target;
    compiler.packages = graph;
    compiler.discovery_workers = compilationWorkerCount(init.environ_map, Lower.parallel_function_threshold);
    const index = ProjectLookup.discoverProviders(&compiler, options.source_path) catch return null;
    // A miss still leaves a freshly resolved graph for this frontend. Never
    // reuse the previous invocation's discovery to authorize a hit.
    pending.discovery = .{ .graph = graph, .index = index };
    const digest = CompilationCache.discoveryKey(graph, index);
    pending.discovery_digest = digest;
    if (!std.mem.eql(u8, &state.discovery, &digest)) return null;
    return state;
}

fn compileLlvmOptions(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    options: Cli.CompileOptions,
    emit_ir: bool,
    command: CompilationTrace.Command,
    startup: CompilationStartup,
) !u8 {
    const target = options.target orelse TargetModule.Target.host() orelse {
        std.debug.print("silex: 'compile --backend llvm' requires a recognized host target\n", .{});
        return 1;
    };
    if (!target.eql(.macos_arm64) or TargetModule.Target.host() == null or
        !TargetModule.Target.host().?.eql(.macos_arm64))
    {
        std.debug.print(
            "silex: LLVM backend {s} is currently available only for the macos-arm64 host; requested '{s}'\n",
            .{ LlvmBackend.version, target.name() },
        );
        return 1;
    }
    var progress = CliProgress.Build.init(init.io);
    defer progress.finish();
    progress.source(.prepare, "LLVM toolchain");
    const tools = try LlvmBackend.resolveTools(init, allocator) orelse return 1;
    var trace = CompilationTrace.Reporter.init(init.io, init.environ_map, .{
        .command = command,
        .backend = "llvm",
        .source_path = options.source_path,
        .target = target.name(),
        .mode = @tagName(options.mode),
        .cache_enabled = options.cache,
        .compiler_version = build_options.version,
    });
    defer trace.write(allocator);
    defer if (options.cache) {
        const statistics = CompilationCache.statistics();
        trace.metrics.cache_entry_hits = statistics.entry_hits;
        trace.metrics.cache_entry_misses = statistics.entry_misses;
        trace.metrics.cache_bytes_read = statistics.bytes_read;
        trace.metrics.cache_bytes_written = statistics.bytes_written;
    };

    // Dependency discovery is shared with the native backend. Rehash those
    // inputs before doing frontend or Release work, exactly as for native.
    // An IR request still needs compilation even when the executable exists.
    const variant = try std.fmt.allocPrint(
        allocator,
        "llvm:{s}:{s}:{s}:{s}:{s}:{s}:{s}:{s}",
        .{ build_options.version, LlvmBackend.version, tools.opt, tools.llc, tools.cpu, target.name(), @tagName(options.mode), options.source_path },
    );
    var pending = startup.pendingSources(&trace);
    defer pending.join();
    const executable_kind = target.executableKind();
    if (options.cache and !emit_ir) {
        var cache_span = trace.span(.cache_validation);
        defer cache_span.finish();
        if (validatedBackendState(init, allocator, options, target, "llvm", &pending)) |state| {
            const key = pending.lookupKey(allocator, init.io, state.files, state.providers, "llvm-compile-v1", variant, compilationWorkerCount(init.environ_map, state.files.len)) catch null;
            if (key) |digest| if (CompilationCache.executableExists(allocator, init.io, digest, executable_kind)) {
                progress.stage(.cache);
                var output_span = trace.span(.output_write);
                defer output_span.finish();
                try CompilationCache.materializeExecutable(allocator, init.io, digest, executable_kind, options.output_path);
                recordOutputSize(&trace, init.io, options.output_path);
                trace.cacheHit(.hit_before_frontend);
                trace.succeeded();
                progress.source(.ready, options.output_path);
                progress.finish();
                return 0;
            };
        }
    }
    defer if (options.cache) CompilationCache.maintainAfterMutation(allocator, init.io);

    progress.source(.analyze, options.source_path);
    var frontend_arena = std.heap.ArenaAllocator.init(init.gpa);
    var frontend_live = true;
    defer if (frontend_live) frontend_arena.deinit();
    const frontend_allocator = frontend_arena.allocator();
    var compiler = Project.Compiler.initWithPackagesAndCache(
        frontend_allocator,
        init.io,
        try globalPackagesRoot(allocator, init.environ_map),
        options.cache,
    );
    configureUserPackageDiscovery(&compiler, init.environ_map);
    if (pending.readers != 0) compiler.discovery_workers = @min(Workers.max_count, inputBudget(init.environ_map) -| pending.readers);
    compiler.target = target;
    if (trace.enabled()) compiler.trace = &trace;
    try configureShaderCompiler(&compiler, allocator, init.environ_map);
    const compilation = compilation: {
        var frontend_span = trace.span(.frontend_total);
        defer frontend_span.finish();
        break :compilation compiler.compileWithDiscovery(options.source_path, &pending) catch |err| switch (err) {
            error.InvalidSource => {
                printSourceDiagnostic(compiler, options.source_path);
                return 1;
            },
            else => return err,
        };
    };
    const boundary_providers = try requiredBoundaryProviders(
        frontend_allocator,
        compilation.boundaries,
        compilation.packages,
    );
    trace.metrics.packages = compilation.metrics.packages;
    trace.metrics.discovered_modules = compilation.metrics.discovered_modules;
    trace.metrics.loaded_modules = compilation.metrics.loaded_modules;
    trace.metrics.parsed_modules = compilation.metrics.parsed_modules;
    trace.metrics.indexed_declarations = compilation.metrics.indexed_declarations;
    trace.metrics.source_bytes_read = compilation.metrics.source_bytes_read;
    trace.metrics.ast_functions = compilation.metrics.ast_functions;
    trace.metrics.portable_functions = compilation.metrics.portable_functions;
    trace.metrics.package_functions_reused = compilation.metrics.package_functions_reused;
    trace.metrics.package_function_misses = compilation.metrics.package_function_misses;
    trace.metrics.package_function_relocation_failures = compilation.metrics.package_function_relocation_failures;
    trace.metrics.package_functions_stored = compilation.metrics.package_functions_stored;
    trace.metrics.boundaries = compilation.boundaries.len;
    trace.metrics.boundary_providers = boundary_providers.len;
    trace.metrics.dependency_files = compilation.files.len;
    if (options.cache) {
        var cache_span = trace.span(.cache_update);
        defer cache_span.finish();
        publishFrontend(allocator, init.io, options.source_path, target.name(), "llvm", &compiler, &compilation, boundary_providers, &pending);
    }
    const backend_input = try BackendTransfer.transfer(allocator, .{
        .ir = compilation.ir,
        .boundaries = compilation.boundaries,
        .providers = boundary_providers,
        .files = compilation.files,
    });
    frontend_arena.deinit();
    frontend_live = false;

    const scoped_program = scoped: {
        var closure_span = trace.span(.program_closure);
        defer closure_span.finish();
        const scope = ProgramScope.executable(allocator, backend_input.ir) catch |err| {
            std.debug.print("silex: cannot close the LLVM program from its entry: {t}\n", .{err});
            return 1;
        };
        trace.metrics.reachable_portable_functions = scope.program.functions.len;
        break :scoped scope.program;
    };
    const worker_count = compilationWorkerCount(init.environ_map, scoped_program.functions.len);
    trace.workers(worker_count);
    var range_counters: @import("Optimize/RangeCache.zig").Counters = .{};
    var release_options = ReleaseOptimizer.Options.forTarget(target, worker_count);
    // LLVM already inlines checked view kernels more profitably after lowering.
    // Keep the shared pass available for Native without obscuring that path.
    release_options.collection_view_inlining = false;
    if (options.cache) {
        if (try @import("Llvm/Store.zig").Store.init(init, allocator)) |store|
            release_options.range_cache = .{ .store = store, .counters = &range_counters };
    }
    const optimized_program = optimized: {
        if (options.mode == .debug) break :optimized scoped_program;
        progress.stage(.optimize);
        var optimize_span = trace.span(.optimization);
        defer optimize_span.finish();
        break :optimized ReleaseOptimizer.optimizeWithOptions(
            allocator,
            scoped_program,
            release_options,
        ) catch |err| {
            std.debug.print("silex: optimizer rejected the portable IR for LLVM: {t}\n", .{err});
            return 1;
        };
    };
    trace.metrics.range_functions_reused = range_counters.hits.load(.monotonic);
    trace.metrics.range_functions_computed = range_counters.misses.load(.monotonic);
    ReleaseVerifier.verifyControlFlow(allocator, optimized_program) catch |err| {
        std.debug.print("silex: LLVM backend rejected the optimized portable IR: {t}\n", .{err});
        return 1;
    };
    if (emit_ir) {
        const text = try Ir.writeText(allocator, optimized_program);
        try progress.writeOutput(text);
    }

    const cache_key = if (options.cache)
        pending.key(
            allocator,
            init.io,
            backend_input.files,
            backend_input.providers,
            "llvm-compile-v1",
            variant,
            compilationWorkerCount(init.environ_map, backend_input.files.len),
        ) catch null
    else
        null;
    if (cache_key) |digest| if (CompilationCache.executableExists(allocator, init.io, digest, executable_kind)) {
        progress.target(target.name(), "llvm/cache");
        progress.stage(.cache);
        progress.source(.write, options.output_path);
        CompilationCache.materializeExecutable(
            allocator,
            init.io,
            digest,
            executable_kind,
            options.output_path,
        ) catch |err| {
            std.debug.print("silex: unable to materialize cached LLVM executable: {t}\n", .{err});
            return 1;
        };
        recordOutputSize(&trace, init.io, options.output_path);
        trace.cacheHit(.hit_after_frontend);
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
        return 0;
    };

    progress.target(target.name(), try std.fmt.allocPrint(allocator, "llvm/{s}", .{@tagName(options.mode)}));
    const linker_path = try nativeLinkerPath(allocator, init.io, init.environ_map, target);
    if (!try LlvmBackend.buildExecutable(init, allocator, .{
        .tools = tools,
        .target = target,
        .linker_path = linker_path,
        .program = optimized_program,
        .worker_count = worker_count,
        .boundaries = backend_input.boundaries,
        .providers = backend_input.providers,
        .mode = options.mode,
        .output_path = options.output_path,
        .trace = &trace,
        .progress = &progress,
        .cache = options.cache,
    })) return 1;
    recordOutputSize(&trace, init.io, options.output_path);
    if (cache_key) |digest| {
        var cache_span = trace.span(.cache_publication);
        defer cache_span.finish();
        CompilationCache.storeExecutableFile(
            allocator,
            init.io,
            digest,
            executable_kind,
            options.output_path,
        );
    }
    trace.succeeded();
    progress.source(.ready, options.output_path);
    progress.finish();
    return 0;
}

fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        else => 255,
    };
}

fn compileNativeOptions(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    options: Cli.CompileOptions,
    emit_ir: bool,
    command: CompilationTrace.Command,
    startup: CompilationStartup,
) !u8 {
    const target = options.target orelse TargetModule.Target.host() orelse {
        std.debug.print("silex: 'compile' requires --target on this host\n", .{});
        return 1;
    };
    var trace = CompilationTrace.Reporter.init(init.io, init.environ_map, .{
        .command = command,
        .backend = "native",
        .source_path = options.source_path,
        .target = target.name(),
        .mode = @tagName(options.mode),
        .cache_enabled = options.cache,
        .compiler_version = build_options.version,
    });
    defer trace.write(allocator);
    defer if (options.cache) {
        const statistics = CompilationCache.statistics();
        trace.metrics.cache_entry_hits = statistics.entry_hits;
        trace.metrics.cache_entry_misses = statistics.entry_misses;
        trace.metrics.cache_bytes_read = statistics.bytes_read;
        trace.metrics.cache_bytes_written = statistics.bytes_written;
    };
    var progress = CliProgress.Build.init(init.io);
    defer progress.finish();
    progress.source(.analyze, options.source_path);
    var pending = startup.pendingSources(&trace);
    defer pending.join();
    const executable_kind = target.executableKind();
    const native_variant = try std.fmt.allocPrint(
        allocator,
        "native:{s}:{s}:{s}:{s}",
        .{ build_options.version, target.name(), @tagName(options.mode), options.source_path },
    );
    {
        var cache_span = trace.span(.cache_validation);
        defer cache_span.finish();
        if (options.cache) if (validatedBackendState(init, allocator, options, target, "native", &pending)) |state| {
            const digest = pending.lookupKey(
                allocator,
                init.io,
                state.files,
                state.providers,
                "compile",
                native_variant,
                compilationWorkerCount(init.environ_map, state.files.len),
            ) catch null;
            if (digest) |key| if (CompilationCache.executableExists(allocator, init.io, key, executable_kind)) {
                progress.target(target.name(), @tagName(options.mode));
                progress.stage(.cache);
                progress.source(.write, options.output_path);
                var materialize_span = trace.span(.output_write);
                CompilationCache.materializeExecutable(allocator, init.io, key, executable_kind, options.output_path) catch |err| {
                    materialize_span.finish();
                    std.debug.print("silex: unable to materialize cached executable: {t}\n", .{err});
                    return 1;
                };
                materialize_span.finish();
                recordOutputSize(&trace, init.io, options.output_path);
                trace.cacheHit(.hit_before_frontend);
                trace.succeeded();
                progress.source(.ready, options.output_path);
                progress.finish();
                return 0;
            };
        };
    }
    // A cache miss may write frontend, machine and executable entries. Keep
    // cleanup off the cache-hit path and enforce the disk budget once after
    // the mutating compilation has completed.
    defer if (options.cache) CompilationCache.maintainAfterMutation(allocator, init.io);

    var frontend_arena = std.heap.ArenaAllocator.init(init.gpa);
    var frontend_live = true;
    defer if (frontend_live) frontend_arena.deinit();
    const frontend_allocator = frontend_arena.allocator();
    var boundaries: []const Boundary.Function = &.{};
    var boundary_providers: []const Packages.BoundaryProvider = &.{};
    var dependency_files: []const []const u8 = &.{};
    const program = program: {
        var compiler = Project.Compiler.initWithPackagesAndCache(
            frontend_allocator,
            init.io,
            try globalPackagesRoot(allocator, init.environ_map),
            options.cache,
        );
        configureUserPackageDiscovery(&compiler, init.environ_map);
        if (pending.readers != 0) compiler.discovery_workers = @min(Workers.max_count, inputBudget(init.environ_map) -| pending.readers);
        compiler.target = target;
        if (trace.enabled()) compiler.trace = &trace;
        try configureShaderCompiler(&compiler, allocator, init.environ_map);
        const compilation = compilation: {
            var frontend_span = trace.span(.frontend_total);
            defer frontend_span.finish();
            break :compilation compiler.compileWithDiscovery(options.source_path, &pending) catch |err| switch (err) {
                error.InvalidSource => {
                    printSourceDiagnostic(compiler, options.source_path);
                    return 1;
                },
                else => return err,
            };
        };
        boundaries = compilation.boundaries;
        boundary_providers = try requiredBoundaryProviders(frontend_allocator, boundaries, compilation.packages);
        // Reused semantic fragments can omit modules from cache_files. The
        // executable depends on their bytes as well as newly analyzed modules.
        dependency_files = compilation.files;
        trace.metrics.packages = compilation.metrics.packages;
        trace.metrics.discovered_modules = compilation.metrics.discovered_modules;
        trace.metrics.loaded_modules = compilation.metrics.loaded_modules;
        trace.metrics.parsed_modules = compilation.metrics.parsed_modules;
        trace.metrics.indexed_declarations = compilation.metrics.indexed_declarations;
        trace.metrics.source_bytes_read = compilation.metrics.source_bytes_read;
        trace.metrics.ast_functions = compilation.metrics.ast_functions;
        trace.metrics.portable_functions = compilation.metrics.portable_functions;
        trace.metrics.package_functions_reused = compilation.metrics.package_functions_reused;
        trace.metrics.package_function_misses = compilation.metrics.package_function_misses;
        trace.metrics.package_function_relocation_failures = compilation.metrics.package_function_relocation_failures;
        trace.metrics.package_functions_stored = compilation.metrics.package_functions_stored;
        trace.metrics.boundaries = boundaries.len;
        trace.metrics.boundary_providers = boundary_providers.len;
        trace.metrics.dependency_files = dependency_files.len;
        if (options.cache) {
            var cache_span = trace.span(.cache_update);
            defer cache_span.finish();
            publishFrontend(allocator, init.io, options.source_path, target.name(), "native", &compiler, &compilation, boundary_providers, &pending);
        }
        const backend_input = try BackendTransfer.transfer(allocator, .{
            .ir = compilation.ir,
            .boundaries = boundaries,
            .providers = boundary_providers,
            .files = dependency_files,
        });
        boundaries = backend_input.boundaries;
        boundary_providers = backend_input.providers;
        dependency_files = backend_input.files;
        frontend_arena.deinit();
        frontend_live = false;
        break :program backend_input.ir;
    };

    if (emit_ir) {
        const text = try Ir.writeText(allocator, program);
        try progress.writeOutput(text);
    }

    if (!target.hasNativeEmitter()) {
        std.debug.print("silex: target '{s}' is recognized but its native backend is not implemented yet\n", .{target.name()});
        return 1;
    }
    const linker_path = try nativeLinkerPath(allocator, init.io, init.environ_map, target);

    progress.target(target.name(), @tagName(options.mode));

    const cache_key = cache_key: {
        var cache_span = trace.span(.cache_validation);
        defer cache_span.finish();
        const key = if (options.cache)
            pending.key(allocator, init.io, dependency_files, boundary_providers, "compile", native_variant, compilationWorkerCount(init.environ_map, dependency_files.len)) catch null
        else
            null;
        if (key) |digest| if (CompilationCache.executableExists(allocator, init.io, digest, executable_kind)) {
            progress.stage(.cache);
            progress.source(.write, options.output_path);
            var materialize_span = trace.span(.output_write);
            CompilationCache.materializeExecutable(allocator, init.io, digest, executable_kind, options.output_path) catch |err| {
                materialize_span.finish();
                std.debug.print("silex: unable to materialize cached executable: {t}\n", .{err});
                return 1;
            };
            materialize_span.finish();
            recordOutputSize(&trace, init.io, options.output_path);
            trace.cacheHit(.hit_after_frontend);
            trace.succeeded();
            progress.source(.ready, options.output_path);
            progress.finish();
            return 0;
        };
        break :cache_key key;
    };

    // Cached outputs are hard links to their canonical artifact. Detach the
    // requested path before a linker or emitter overwrites it so an older
    // content-addressed entry can never be mutated in place.
    Io.Dir.cwd().deleteFile(init.io, options.output_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            std.debug.print("silex: unable to replace '{s}': {t}\n", .{ options.output_path, err });
            return 1;
        },
    };

    const scoped_program = scoped_program: {
        var closure_span = trace.span(.program_closure);
        defer closure_span.finish();
        const scope = ProgramScope.executable(allocator, program) catch |err| {
            std.debug.print("silex: cannot close the native program from its entry: {t}\n", .{err});
            return 1;
        };
        trace.metrics.reachable_portable_functions = scope.program.functions.len;
        break :scoped_program scope.program;
    };
    const worker_count = compilationWorkerCount(init.environ_map, scoped_program.functions.len);
    trace.workers(worker_count);
    progress.stage(.optimize);
    const native_ir = native_ir: {
        var optimize_span = trace.span(.optimization);
        defer optimize_span.finish();
        break :native_ir switch (options.mode) {
            .debug => DebugOptimizer.prepare(allocator, scoped_program, worker_count) catch |err| {
                std.debug.print("silex: Debug preparation rejected the portable IR: {t}\n", .{err});
                return 1;
            },
            .release => ReleaseOptimizer.optimizeWithOptions(
                allocator,
                scoped_program,
                ReleaseOptimizer.Options.forTarget(target, worker_count),
            ) catch |err| {
                std.debug.print("silex: optimizer rejected the portable IR: {t}\n", .{err});
                return 1;
            },
        };
    };
    const lower_mode = lowerModeForTarget(options.mode, target);
    progress.stage(.lower);
    var machine = machine: {
        var lower_span = trace.span(.lowering);
        defer lower_span.finish();
        break :machine (if (options.mode == .debug)
            Lower.lowerPreparedDebug(allocator, native_ir, boundaries, worker_count, .{
                .target = target,
                .cache = if (options.cache) .{ .io = init.io, .source_path = options.source_path } else null,
                .reused = &trace.metrics.debug_machine_functions_reused,
                .lowering_reused = &trace.metrics.debug_machine_lowering_reused,
            })
        else if (options.cache)
            Lower.lowerCachedWithBoundariesAndWorkers(allocator, init.io, native_ir, boundaries, lower_mode, worker_count)
        else
            Lower.lowerWithBoundariesAndWorkers(allocator, native_ir, boundaries, lower_mode, worker_count)) catch |err| {
            std.debug.print("silex: native backend cannot lower this program: {t}\n", .{err});
            return 1;
        };
    };
    if (options.mode == .release and (target.eql(.macos_x64) or target.eql(.linux_x64) or target.eql(.windows_x64))) {
        var allocation_span = trace.span(.register_allocation);
        defer allocation_span.finish();
        machine = X64RegisterAllocation.allocateProgram(allocator, machine) catch |err| {
            std.debug.print("silex: X64 register allocation failed: {t}\n", .{err});
            return 1;
        };
    }
    trace.metrics.machine_functions = machine.functions.len;
    progress.stage(.emit);
    if ((target.eql(.macos_arm64) or target.eql(.macos_x64)) and
        (options.mode == .debug or boundary_providers.len != 0 or MacOSLink.requiresSystemLink(machine.external_functions) or
            (target.eql(.macos_x64) and machine.external_functions.len != 0)))
    {
        const object = object: {
            var emit_span = trace.span(.emission);
            defer emit_span.finish();
            if (target.eql(.macos_arm64)) break :object MachOObject.emit(allocator, machine) catch |err| {
                std.debug.print("silex: cannot emit relocatable native object: {t}\n", .{err});
                return 1;
            };
            var image = X64Encoder.encodeDarwinObject(allocator, machine) catch |err| {
                std.debug.print("silex: macos-x64 encoder cannot emit a linked object: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            break :object MachOX64Object.emit(allocator, machine, &image) catch |err| {
                std.debug.print("silex: cannot emit relocatable native object: {t}\n", .{err});
                return 1;
            };
        };
        const object_path = try linkedObjectPath(allocator, options, boundary_providers);
        defer if (options.mode == .release) Io.Dir.cwd().deleteFile(init.io, object_path) catch {};
        if (std.fs.path.dirname(object_path)) |directory| try Io.Dir.cwd().createDirPath(init.io, directory);
        {
            var write_span = trace.span(.output_write);
            defer write_span.finish();
            const file = try Io.Dir.cwd().createFile(init.io, object_path, .{});
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, object);
        }
        try CompilationCache.ensureOutputParent(init.io, options.output_path);
        progress.stage(.link);
        {
            var link_span = trace.span(.linking);
            defer link_span.finish();
            MacOSLink.executable(
                allocator,
                init.io,
                linker_path,
                target,
                object_path,
                options.output_path,
                boundary_providers,
                machine.external_functions,
            ) catch |err| {
                std.debug.print("silex: cannot link native package artifacts: {t}\n", .{err});
                return 1;
            };
        }
        recordOutputSize(&trace, init.io, options.output_path);
        if (cache_key) |digest| {
            var publish_span = trace.span(.cache_publication);
            defer publish_span.finish();
            storeLinkedExecutable(allocator, init.io, digest, executable_kind, options.output_path);
        }
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
        return 0;
    }
    if ((target.eql(.linux_x64) or target.eql(.windows_x64)) and boundary_providers.len != 0) {
        const object = object: {
            var emit_span = trace.span(.emission);
            defer emit_span.finish();
            var image = (if (target.eql(.linux_x64))
                X64Encoder.encodeLinuxObject(allocator, machine)
            else
                X64Encoder.encodeWindowsObject(allocator, machine)) catch |err| {
                std.debug.print("silex: {s} encoder cannot emit a linked object: {t}\n", .{ target.name(), err });
                return 1;
            };
            defer image.deinit(allocator);
            break :object (if (target.eql(.linux_x64))
                X64Object.emitElf(allocator, machine, image)
            else
                X64Object.emitCoff(allocator, machine, image)) catch |err| {
                std.debug.print("silex: cannot emit a {s} relocatable object: {t}\n", .{ target.name(), err });
                return 1;
            };
        };
        const object_path = try linkedObjectPath(allocator, options, boundary_providers);
        defer Io.Dir.cwd().deleteFile(init.io, object_path) catch {};
        if (std.fs.path.dirname(object_path)) |directory| try Io.Dir.cwd().createDirPath(init.io, directory);
        {
            var write_span = trace.span(.output_write);
            defer write_span.finish();
            const file = try Io.Dir.cwd().createFile(init.io, object_path, .{});
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, object);
        }
        try CompilationCache.ensureOutputParent(init.io, options.output_path);
        progress.stage(.link);
        {
            var link_span = trace.span(.linking);
            defer link_span.finish();
            NativeLink.executable(allocator, init.io, linker_path, target, object_path, options.output_path, boundary_providers) catch |err| {
                std.debug.print("silex: cannot link native package artifacts for {s}: {t}\n", .{ target.name(), err });
                return 1;
            };
        }
        recordOutputSize(&trace, init.io, options.output_path);
        if (cache_key) |digest| {
            var publish_span = trace.span(.cache_publication);
            defer publish_span.finish();
            storeLinkedExecutable(allocator, init.io, digest, executable_kind, options.output_path);
        }
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
        return 0;
    }
    if (target.eql(.windows_arm64)) {
        const object = object: {
            var emit_span = trace.span(.emission);
            defer emit_span.finish();
            break :object Arm64Object.emitWindows(allocator, machine) catch |err| {
                std.debug.print("silex: cannot emit a Windows ARM64 relocatable object: {t}\n", .{err});
                return 1;
            };
        };
        const object_path = try linkedObjectPath(allocator, options, boundary_providers);
        defer Io.Dir.cwd().deleteFile(init.io, object_path) catch {};
        if (std.fs.path.dirname(object_path)) |directory| try Io.Dir.cwd().createDirPath(init.io, directory);
        {
            var write_span = trace.span(.output_write);
            defer write_span.finish();
            const file = try Io.Dir.cwd().createFile(init.io, object_path, .{});
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, object);
        }
        try CompilationCache.ensureOutputParent(init.io, options.output_path);
        progress.stage(.link);
        {
            var link_span = trace.span(.linking);
            defer link_span.finish();
            NativeLink.executable(allocator, init.io, linker_path, target, object_path, options.output_path, boundary_providers) catch |err| {
                std.debug.print("silex: cannot link the Windows ARM64 executable: {t}\n", .{err});
                return 1;
            };
        }
        recordOutputSize(&trace, init.io, options.output_path);
        if (cache_key) |digest| {
            var publish_span = trace.span(.cache_publication);
            defer publish_span.finish();
            storeLinkedExecutable(allocator, init.io, digest, executable_kind, options.output_path);
        }
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
        return 0;
    }
    if (target.eql(.linux_arm64) and boundary_providers.len != 0) {
        const object = object: {
            var emit_span = trace.span(.emission);
            defer emit_span.finish();
            break :object Arm64Object.emitLinux(allocator, machine) catch |err| {
                std.debug.print("silex: cannot emit a Linux ARM64 relocatable object: {t}\n", .{err});
                return 1;
            };
        };
        const object_path = try linkedObjectPath(allocator, options, boundary_providers);
        defer Io.Dir.cwd().deleteFile(init.io, object_path) catch {};
        if (std.fs.path.dirname(object_path)) |directory| try Io.Dir.cwd().createDirPath(init.io, directory);
        {
            var write_span = trace.span(.output_write);
            defer write_span.finish();
            const file = try Io.Dir.cwd().createFile(init.io, object_path, .{});
            defer file.close(init.io);
            try file.writeStreamingAll(init.io, object);
        }
        try CompilationCache.ensureOutputParent(init.io, options.output_path);
        progress.stage(.link);
        {
            var link_span = trace.span(.linking);
            defer link_span.finish();
            NativeLink.executable(allocator, init.io, linker_path, target, object_path, options.output_path, boundary_providers) catch |err| {
                std.debug.print("silex: cannot link native package artifacts for linux-arm64: {t}\n", .{err});
                return 1;
            };
        }
        recordOutputSize(&trace, init.io, options.output_path);
        if (cache_key) |digest| {
            var publish_span = trace.span(.cache_publication);
            defer publish_span.finish();
            storeLinkedExecutable(allocator, init.io, digest, executable_kind, options.output_path);
        }
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
        return 0;
    }
    const executable = executable: {
        var emit_span = trace.span(.emission);
        defer emit_span.finish();
        if (target.eql(.macos_arm64)) break :executable MachO.emit(allocator, machine) catch |err| {
            std.debug.print("silex: cannot emit native executable: {t}\n", .{err});
            return 1;
        };
        if (target.eql(.macos_x64)) {
            var image = X64Encoder.encodeDarwin(allocator, machine) catch |err| {
                std.debug.print("silex: macOS X64 encoder cannot emit this program yet: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            break :executable MachOX64.emit(allocator, image) catch |err| {
                std.debug.print("silex: cannot emit macOS X64 Mach-O executable: {t}\n", .{err});
                return 1;
            };
        }
        if (target.eql(.linux_x64)) {
            var image = X64Encoder.encodeLinux(allocator, machine) catch |err| {
                std.debug.print("silex: Linux X64 encoder cannot emit this program yet: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            break :executable Elf.emit(allocator, .x64, image.code, image.entry_offset) catch |err| {
                std.debug.print("silex: cannot emit Linux ELF executable: {t}\n", .{err});
                return 1;
            };
        }
        if (target.eql(.linux_arm64)) {
            const main_id = findMachineMain(machine) orelse {
                std.debug.print("silex: Linux ARM64 executable has no valid main function\n", .{});
                return 1;
            };
            var image = Arm64Encoder.encodeLinux(allocator, machine, .{ .standalone_main = main_id }) catch |err| {
                std.debug.print("silex: Linux ARM64 encoder cannot emit this program yet: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            break :executable Elf.emit(allocator, .arm64, image.code, image.entry_offset.?) catch |err| {
                std.debug.print("silex: cannot emit Linux ARM64 ELF executable: {t}\n", .{err});
                return 1;
            };
        }
        if (target.eql(.windows_x64)) {
            var image = X64Encoder.encodeWindows(allocator, machine) catch |err| {
                std.debug.print("silex: Windows X64 encoder cannot emit this program yet: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            break :executable PE.emitX64(
                allocator,
                .x64,
                image.code,
                image.entry_offset,
                image.windows_import_sites,
            ) catch |err| {
                std.debug.print("silex: cannot emit Windows PE32+ executable: {t}\n", .{err});
                return 1;
            };
        }
        if (target.eql(.windows_arm64)) {
            const main_id = findMachineMain(machine) orelse {
                std.debug.print("silex: Windows ARM64 executable has no valid main function\n", .{});
                return 1;
            };
            var image = Arm64Encoder.encodeWindows(allocator, machine, .{ .executable_main = main_id }) catch |err| {
                std.debug.print("silex: Windows ARM64 encoder cannot emit this program yet: {t}\n", .{err});
                return 1;
            };
            defer image.deinit(allocator);
            const sites = try allocator.alloc(WindowsImports.Arm64Site, image.external_call_sites.len);
            defer allocator.free(sites);
            for (image.external_call_sites, 0..) |site, index| {
                const symbol = site.windows_symbol orelse symbol: {
                    if (site.function >= machine.external_functions.len) return error.InvalidProgram;
                    const external = machine.external_functions[site.function];
                    if (std.mem.eql(u8, external.provider, "Windows.bcrypt_primitives") and
                        std.mem.eql(u8, external.source_name, "ProcessPrng"))
                    {
                        break :symbol WindowsImports.Symbol.process_prng;
                    }
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and
                        std.mem.eql(u8, external.source_name, "QueryPerformanceCounter"))
                    {
                        break :symbol WindowsImports.Symbol.query_performance_counter;
                    }
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and
                        std.mem.eql(u8, external.source_name, "QueryPerformanceFrequency"))
                    {
                        break :symbol WindowsImports.Symbol.query_performance_frequency;
                    }
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and
                        std.mem.eql(u8, external.source_name, "GetSystemTimeAsFileTime"))
                    {
                        break :symbol WindowsImports.Symbol.get_system_time_as_file_time;
                    }
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_write")) break :symbol .crt_write;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_read")) break :symbol .crt_read;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_isatty")) break :symbol .crt_isatty;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_wopen")) break :symbol .crt_wopen;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_close")) break :symbol .crt_close;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_commit")) break :symbol .crt_commit;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_lseeki64")) break :symbol .crt_lseeki64;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "_chsize_s")) break :symbol .crt_chsize_s;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "__p___argc")) break :symbol .crt_p_argc;
                    if (std.mem.eql(u8, external.provider, "Windows.ucrtbase") and std.mem.eql(u8, external.source_name, "__p___wargv")) break :symbol .crt_p_wargv;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetStdHandle")) break :symbol .get_std_handle;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetConsoleScreenBufferInfo")) break :symbol .get_console_screen_buffer_info;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetConsoleMode")) break :symbol .get_console_mode;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetConsoleMode")) break :symbol .set_console_mode;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetConsoleCP")) break :symbol .get_console_cp;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetConsoleCP")) break :symbol .set_console_cp;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "WaitForSingleObject")) break :symbol .wait_for_single_object;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetCurrentDirectoryW")) break :symbol .get_current_directory_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetCurrentDirectoryW")) break :symbol .set_current_directory_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetModuleFileNameW")) break :symbol .get_module_file_name_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetCurrentProcessId")) break :symbol .get_current_process_id;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetEnvironmentVariableW")) break :symbol .get_environment_variable_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetEnvironmentVariableW")) break :symbol .set_environment_variable_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetEnvironmentStringsW")) break :symbol .get_environment_strings_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "FreeEnvironmentStringsW")) break :symbol .free_environment_strings_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetFileAttributesExW")) break :symbol .get_file_attributes_ex_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "FindFirstFileW")) break :symbol .find_first_file_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "FindNextFileW")) break :symbol .find_next_file_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "FindClose")) break :symbol .find_close;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CreateDirectoryW")) break :symbol .create_directory_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "DeleteFileW")) break :symbol .delete_file_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "RemoveDirectoryW")) break :symbol .remove_directory_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "MoveFileExW")) break :symbol .move_file_ex_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CopyFileW")) break :symbol .copy_file_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetFileAttributesW")) break :symbol .set_file_attributes_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetFullPathNameW")) break :symbol .get_full_path_name_w;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "GetAddrInfoW")) break :symbol .get_addr_info_w;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "FreeAddrInfoW")) break :symbol .free_addr_info_w;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "WSAStartup")) break :symbol .wsa_startup;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "WSACleanup")) break :symbol .wsa_cleanup;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "socket")) break :symbol .wsa_socket;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "connect")) break :symbol .wsa_connect;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "bind")) break :symbol .wsa_bind;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "listen")) break :symbol .wsa_listen;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "accept")) break :symbol .wsa_accept;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "recv")) break :symbol .wsa_recv;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "send")) break :symbol .wsa_send;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "shutdown")) break :symbol .wsa_shutdown;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "closesocket")) break :symbol .wsa_close_socket;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "getsockname")) break :symbol .wsa_getsockname;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "getpeername")) break :symbol .wsa_getpeername;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "setsockopt")) break :symbol .wsa_setsockopt;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "sendto")) break :symbol .wsa_sendto;
                    if (std.mem.eql(u8, external.provider, "Windows.ws2_32") and std.mem.eql(u8, external.source_name, "recvfrom")) break :symbol .wsa_recvfrom;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CreatePipe")) break :symbol .create_pipe;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "SetHandleInformation")) break :symbol .set_handle_information;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CreateProcessW")) break :symbol .create_process_w;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "ReadFile")) break :symbol .read_file;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "WriteFile")) break :symbol .write_file;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "PeekNamedPipe")) break :symbol .peek_named_pipe;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CloseHandle")) break :symbol .close_handle;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "TerminateProcess")) break :symbol .terminate_process;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetExitCodeProcess")) break :symbol .get_exit_code_process;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "GetLastError")) break :symbol .get_last_error;
                    if (std.mem.eql(u8, external.provider, "Windows.kernel32") and std.mem.eql(u8, external.source_name, "CreateThread")) break :symbol .create_thread;
                    return error.InvalidProgram;
                };
                sites[index] = .{ .instruction_offset = site.instruction_offset, .symbol = symbol };
            }
            break :executable PE.emitArm64(allocator, image.code, image.entry_offset.?, sites) catch |err| {
                std.debug.print("silex: cannot emit Windows ARM64 PE32+ executable: {t}\n", .{err});
                return 1;
            };
        }
        unreachable;
    };

    trace.metrics.output_bytes = executable.len;
    progress.source(.write, options.output_path);
    const status = status: {
        var write_span = trace.span(.output_write);
        defer write_span.finish();
        break :status writeExecutable(init, options.output_path, executable);
    };
    if (status == 0) {
        if (cache_key) |digest| {
            var publish_span = trace.span(.cache_publication);
            defer publish_span.finish();
            CompilationCache.storeExecutableFile(
                allocator,
                init.io,
                digest,
                executable_kind,
                options.output_path,
            );
        }
        trace.succeeded();
        progress.source(.ready, options.output_path);
        progress.finish();
    }
    return status;
}

fn recordOutputSize(trace: *CompilationTrace.Reporter, io: Io, output_path: []const u8) void {
    if (!trace.enabled()) return;
    const status = Io.Dir.cwd().statFile(io, output_path, .{}) catch return;
    trace.metrics.output_bytes = @intCast(status.size);
}

fn storeLinkedExecutable(
    allocator: std.mem.Allocator,
    io: Io,
    digest: [std.crypto.hash.Blake3.digest_length]u8,
    executable_kind: []const u8,
    output_path: []const u8,
) void {
    CompilationCache.storeExecutableFile(allocator, io, digest, executable_kind, output_path);
}

fn requiredBoundaryProviders(
    allocator: std.mem.Allocator,
    boundaries: []const Boundary.Function,
    graph: ?Packages.Graph,
) ![]const Packages.BoundaryProvider {
    const packages = graph orelse return &.{};
    var providers: std.ArrayList(Packages.BoundaryProvider) = .empty;
    var selections: std.ArrayList(BoundaryProviderKey) = .empty;
    defer selections.deinit(allocator);
    for (boundaries) |boundary| {
        const provider = packages.boundaryProvider(boundary.owner, boundary.provider) orelse continue;
        try appendBoundaryProvider(allocator, packages, boundary.owner, provider, &selections, &providers);
    }
    return providers.toOwnedSlice(allocator);
}

const BoundaryProviderKey = struct {
    owner: usize,
    name: []const u8,
};

fn appendBoundaryProvider(
    allocator: std.mem.Allocator,
    graph: Packages.Graph,
    owner: usize,
    provider: Packages.BoundaryProvider,
    selections: *std.ArrayList(BoundaryProviderKey),
    providers: *std.ArrayList(Packages.BoundaryProvider),
) !void {
    for (selections.items) |selection| {
        if (selection.owner == owner and std.mem.eql(u8, selection.name, provider.name)) return;
    }
    try selections.append(allocator, .{ .owner = owner, .name = provider.name });
    try providers.append(allocator, provider);
    for (provider.requires) |requirement| {
        const required = graph.requiredBoundaryProvider(owner, requirement) orelse continue;
        try appendBoundaryProvider(allocator, graph, required.owner, required.provider, selections, providers);
    }
}

test "select required boundary providers after their owner" {
    const dependency_provider: Packages.BoundaryProvider = .{
        .name = "SDL3",
        .frameworks = &.{"Metal"},
        .libraries = &.{},
    };
    const root_provider: Packages.BoundaryProvider = .{
        .name = "SDL3_mixer",
        .frameworks = &.{},
        .libraries = &.{},
        .requires = &.{.{ .package = "GFX", .provider = "SDL3" }},
    };
    const dependencies = [_]Packages.Dependency{.{
        .name = "GFX",
        .package = 1,
        .constraint = .{ .kind = .caret, .version = .{ .major = 1, .minor = 0, .patch = 0 } },
    }};
    const packages = [_]Packages.Package{
        .{
            .name = "GFX.Audio",
            .version = .{ .major = 1, .minor = 0, .patch = 0 },
            .origin = .project,
            .root = "GFX.Audio",
            .module_roots = &.{},
            .inactive_modules = &.{},
            .dependencies = &dependencies,
            .boundary_providers = &.{root_provider},
        },
        .{
            .name = "GFX",
            .version = .{ .major = 1, .minor = 0, .patch = 0 },
            .origin = .workspace_link,
            .root = "GFX",
            .module_roots = &.{},
            .inactive_modules = &.{},
            .dependencies = &.{},
            .boundary_providers = &.{dependency_provider},
        },
    };
    const boundaries = [_]Boundary.Function{.{
        .name = "initialize",
        .provider = "Boundary.SDL3_mixer",
        .source_name = "MIX_Init",
        .parameters = &.{},
        .return_type = .int32,
        .owner = 0,
    }};
    const selected = try requiredBoundaryProviders(std.testing.allocator, &boundaries, .{
        .packages = &packages,
        .explicit = true,
    });
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expectEqualStrings("SDL3_mixer", selected[0].name);
    try std.testing.expectEqualStrings("SDL3", selected[1].name);
}

fn linkedObjectPath(
    allocator: std.mem.Allocator,
    options: Cli.CompileOptions,
    providers: []const Packages.BoundaryProvider,
) ![]const u8 {
    if (options.mode == .debug) return std.fmt.allocPrint(allocator, "{s}.silex.o", .{options.output_path});
    var dependencies: std.ArrayList([]const u8) = .empty;
    try dependencies.appendSlice(allocator, &.{ options.source_path, options.output_path, @tagName(options.mode) });
    for (providers) |provider| if (provider.archive) |archive| try dependencies.append(allocator, archive);
    const digest = CompilationCache.artifactKey("linked-object", dependencies.items);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(allocator, ".silex/link/{s}.o", .{hex[0..16]});
}

fn findMachineMain(program: @import("Arm64/Machine.zig").Program) ?usize {
    for (program.functions, 0..) |function, index| {
        if (std.mem.eql(u8, function.name, "main") and function.parameter_count == 0) return index;
    }
    return null;
}

fn printSourceDiagnostic(compiler: Project.Compiler, source_path: []const u8) void {
    const diagnostic = compiler.diagnostic orelse {
        std.debug.print("{s}: error: compilation failed without a source diagnostic\n", .{source_path});
        return;
    };
    std.debug.print("{s}:{d}:{d}: error: {s}\n", .{
        compiler.diagnosticPath(source_path),
        diagnostic.position.line,
        diagnostic.position.column,
        diagnostic.message,
    });
}

fn writeExecutable(init: std.process.Init, output_path: []const u8, executable: []const u8) u8 {
    CompilationCache.ensureOutputParent(init.io, output_path) catch |err| {
        std.debug.print("silex: unable to create output directory for '{s}': {t}\n", .{ output_path, err });
        return 1;
    };
    const file = Io.Dir.cwd().createFile(init.io, output_path, .{
        .permissions = .executable_file,
    }) catch |err| {
        std.debug.print("silex: unable to create '{s}': {t}\n", .{ output_path, err });
        return 1;
    };
    defer file.close(init.io);
    file.writeStreamingAll(init.io, executable) catch |err| {
        std.debug.print("silex: unable to write '{s}': {t}\n", .{ output_path, err });
        return 1;
    };
    file.setPermissions(init.io, .executable_file) catch |err| {
        std.debug.print("silex: unable to make '{s}' executable: {t}\n", .{ output_path, err });
        return 1;
    };
    return 0;
}

fn runArtifactPath(allocator: std.mem.Allocator, options: Cli.RunOptions, target: TargetModule.Target) ![]const u8 {
    const digest = CompilationCache.artifactKey("run-executable", &.{
        @tagName(options.backend),
        build_options.version,
        options.source_path,
        target.name(),
        @tagName(options.mode),
    });
    const hex = std.fmt.bytesToHex(digest, .lower);
    const extension = target.executableExtension();
    return std.fmt.allocPrint(
        allocator,
        ".silex/run/{s}-{s}-{s}-{s}-{s}{s}",
        .{ std.fs.path.stem(options.source_path), @tagName(options.backend), target.name(), @tagName(options.mode), hex[0..16], extension },
    );
}

test "run artifact identity separates native and LLVM backends" {
    const native = try runArtifactPath(std.testing.allocator, .{
        .source_path = "Examples/Main.sx",
        .emit_ir = false,
        .mode = .release,
        .cache = true,
        .backend = .native,
    }, .macos_arm64);
    defer std.testing.allocator.free(native);
    const llvm = try runArtifactPath(std.testing.allocator, .{
        .source_path = "Examples/Main.sx",
        .emit_ir = false,
        .mode = .release,
        .cache = true,
        .backend = .llvm,
    }, .macos_arm64);
    defer std.testing.allocator.free(llvm);
    try std.testing.expect(std.mem.indexOf(u8, native, "-native-") != null);
    try std.testing.expect(std.mem.indexOf(u8, llvm, "-llvm-") != null);
    try std.testing.expect(!std.mem.eql(u8, native, llvm));
}

fn executeCompiled(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    executable_path: []const u8,
    source_path: []const u8,
    mode: Cli.Mode,
    backend: Cli.Backend,
) !u8 {
    const current_directory = try std.process.currentPathAlloc(init.io, allocator);
    const absolute_executable = try std.fs.path.resolve(allocator, &.{ current_directory, executable_path });
    const source_directory = std.fs.path.dirname(source_path) orelse ".";
    const absolute_source_directory = try std.fs.path.resolve(allocator, &.{ current_directory, source_directory });
    var child = std.process.spawn(init.io, .{
        .argv = &.{absolute_executable},
        .cwd = .{ .path = absolute_source_directory },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        std.debug.print("silex: unable to run '{s}': {t}\n", .{ executable_path, err });
        return 1;
    };
    defer child.kill(init.io);
    return switch (try child.wait(init.io)) {
        .exited => |code| code,
        .signal => |signal| terminated: {
            const diagnostic = if (backend == .native)
                try NativeTermination.programDiagnostic(
                    allocator,
                    @intFromEnum(signal),
                    source_path,
                    absolute_executable,
                    mode,
                )
            else
                try llvmProgramDiagnostic(
                    allocator,
                    @intFromEnum(signal),
                    source_path,
                    absolute_executable,
                    mode,
                );
            std.debug.print("{s}", .{diagnostic});
            break :terminated 1;
        },
        .stopped => |signal| stopped: {
            const description = try NativeTermination.stoppedDescription(allocator, @intFromEnum(signal));
            std.debug.print("silex: program stopped by {s}\n", .{description});
            break :stopped 1;
        },
        .unknown => |status| unknown: {
            std.debug.print("silex: program terminated with unknown status {d}\n", .{status});
            break :unknown 1;
        },
    };
}

fn llvmProgramDiagnostic(
    allocator: std.mem.Allocator,
    signal: u32,
    source_path: []const u8,
    executable_path: []const u8,
    mode: Cli.Mode,
) ![]const u8 {
    const description = try NativeTermination.stoppedDescription(allocator, signal);
    return std.fmt.allocPrint(
        allocator,
        "silex: LLVM program terminated by {s}\n" ++
            "silex: source: {s}\n" ++
            "silex: LLVM mode: {s}\n" ++
            "silex: retained executable: {s}\n" ++
            "silex: reproduce: silex run \"{s}\" --backend llvm --debug --nocache\n",
        .{ description, source_path, if (mode == .debug) "Debug" else "Release", executable_path, source_path },
    );
}

fn printCliDiagnostic(command: []const u8, diagnostic: Cli.Diagnostic) void {
    switch (diagnostic.kind) {
        .missing_source => if (std.mem.eql(u8, command, "test"))
            std.debug.print("silex: 'test' expects one source file or directory\n", .{})
        else
            std.debug.print("silex: '{s}' expects one source file\n", .{command}),
        .multiple_sources => if (std.mem.eql(u8, command, "test"))
            std.debug.print("silex: 'test' accepts only one source file or directory, found '{s}'\n", .{diagnostic.argument.?})
        else if (std.mem.eql(u8, command, "run"))
            std.debug.print("silex: 'run' accepts only one source file or directory, found '{s}'\n", .{diagnostic.argument.?})
        else
            std.debug.print("silex: '{s}' accepts only one source file, found '{s}'\n", .{ command, diagnostic.argument.? }),
        .missing_package => std.debug.print("silex: '{s}' expects one package directory or name\n", .{command}),
        .multiple_packages => std.debug.print(
            "silex: '{s}' accepts only one package directory or name, found '{s}'\n",
            .{ command, diagnostic.argument.? },
        ),
        .missing_output => if (diagnostic.argument) |argument|
            std.debug.print("silex: option '{s}' expects an output path\n", .{argument})
        else
            std.debug.print("silex: 'compile' expects -o or --output followed by an executable path\n", .{}),
        .duplicate_output => std.debug.print("silex: output is specified more than once by '{s}'\n", .{diagnostic.argument.?}),
        .missing_target => std.debug.print("silex: option '--target' expects a target name\n", .{}),
        .duplicate_target => std.debug.print("silex: target is specified more than once\n", .{}),
        .unknown_target => std.debug.print("silex: unknown target '{s}'; expected macos-arm64, macos-x64, linux-arm64, linux-x64, windows-arm64 or windows-x64\n", .{diagnostic.argument.?}),
        .missing_backend => std.debug.print("silex: option '--backend' expects 'native' or 'llvm'\n", .{}),
        .duplicate_backend => std.debug.print("silex: backend is specified more than once\n", .{}),
        .unknown_backend => std.debug.print("silex: unknown backend '{s}'; expected 'native' or 'llvm'\n", .{diagnostic.argument.?}),
        .missing_workspace => std.debug.print("silex: option '--workspace' expects a directory\n", .{}),
        .duplicate_workspace => std.debug.print("silex: workspace is specified more than once\n", .{}),
        .duplicate_dev => std.debug.print("silex: development dependencies are requested more than once\n", .{}),
        .duplicate_suite => std.debug.print("silex: package suite is requested more than once\n", .{}),
        .duplicate_dry_run => std.debug.print("silex: dry run is requested more than once\n", .{}),
        .unknown_action => std.debug.print("silex: unknown '{s}' action '{s}'; expected 'resolve' or no action\n", .{ command, diagnostic.argument.? }),
        .conflicting_modes => std.debug.print("silex: Debug and Release modes are mutually exclusive near '{s}'\n", .{diagnostic.argument.?}),
        .option_unavailable => std.debug.print("silex: option '{s}' is unavailable for '{s}'\n", .{ diagnostic.argument.?, command }),
        .unknown_option => std.debug.print("silex: unknown option '{s}'\n", .{diagnostic.argument.?}),
    }
}

fn isHelp(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h");
}

fn isVersion(argument: []const u8) bool {
    return std.mem.eql(u8, argument, "--version") or std.mem.eql(u8, argument, "-V");
}

fn printVersion(io: Io) !u8 {
    var buffer: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "silex {s}\n", .{build_options.version}) catch unreachable;
    try Io.File.stdout().writeStreamingAll(io, text);
    return 0;
}

fn globalPackagesRoot(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]const u8 {
    const root = try DataRoot.get(allocator, environment) orelse return null;
    return try std.fs.path.join(allocator, &.{ root, "packages" });
}

fn globalToolchainRoot(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]const u8 {
    const root = try DataRoot.get(allocator, environment) orelse return null;
    return try std.fs.path.join(allocator, &.{ root, "toolchain" });
}

fn globalRegistryRoot(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]const u8 {
    const root = try DataRoot.get(allocator, environment) orelse return null;
    return try std.fs.path.join(allocator, &.{ root, "registry" });
}

fn globalGitHubAuthorizationPath(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]const u8 {
    const root = try DataRoot.get(allocator, environment) orelse return null;
    return try std.fs.path.join(allocator, &.{ root, "auth", "github.json" });
}

fn nativeLinkerPath(
    allocator: std.mem.Allocator,
    io: Io,
    environment: *const std.process.Environ.Map,
    target: TargetModule.Target,
) ![]const u8 {
    const root = try globalToolchainRoot(allocator, environment) orelse return "zig";
    const host = TargetModule.Target.host() orelse target;
    if (!host.hasNativeEmitter()) return "zig";
    const managed = try ToolchainSetup.linkerExecutablePath(allocator, root, host);
    const file = Io.Dir.cwd().openFile(io, managed, .{}) catch return "zig";
    file.close(io);
    return managed;
}

fn configureShaderCompiler(
    compiler: *Project.Compiler,
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !void {
    compiler.shadercross_path = try shaderCompilerPath(allocator, environment);
    compiler.shader_worker_count = compilationWorkerCount(environment, Lower.parallel_function_threshold);
}

fn shaderCompilerPath(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !?[]const u8 {
    const root = try globalToolchainRoot(allocator, environment) orelse return null;
    const host = TargetModule.Target.host() orelse return null;
    if (!host.hasNativeEmitter()) return null;
    return try ToolchainSetup.executablePath(allocator, root, host);
}

fn lowerModeForTarget(mode: Cli.Mode, target: TargetModule.Target) Lower.Mode {
    if (mode == .release and (target.eql(.macos_arm64) or target.eql(.linux_arm64))) return .release;
    // X64 starts from the stack-compatible machine form, then applies its own
    // target-specific scalar allocation after lowering.
    return .debug;
}

fn requestedWorkers(environment: *const std.process.Environ.Map) ?u16 {
    return if (environment.get("SILEX_COMPILATION_WORKERS")) |value|
        std.fmt.parseInt(u16, value, 10) catch null
    else
        null;
}

fn inputBudget(environment: *const std.process.Environ.Map) u16 {
    const available = std.Thread.getCpuCount() catch return 1;
    // Beyond three readers and three scanners, extra concurrent filesystem
    // calls can slow down discovery even when CPU cores are available.
    const limit = 6;
    return @intCast(@max(1, @min(available, requestedWorkers(environment) orelse limit, limit)));
}

fn compilationWorkerCount(environment: *const std.process.Environ.Map, function_count: usize) u16 {
    return Lower.selectedWorkerCount(function_count, requestedWorkers(environment));
}

fn configureUserPackageDiscovery(
    compiler: *Project.Compiler,
    environment: *const std.process.Environ.Map,
) void {
    compiler.discovery_workers = compilationWorkerCount(environment, Lower.parallel_function_threshold);
    if (environment.get("SILEX_USER_PACKAGE_ALLOWLIST")) |value|
        compiler.restrictUserPackages(value);
}

test "user package discovery can be restricted independently of the user home" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", "/Users/example");
    var compiler = Project.Compiler.init(std.testing.allocator, std.testing.io);
    configureUserPackageDiscovery(&compiler, &environment);
    try std.testing.expectEqual(@as(?[]const u8, null), compiler.user_package_allowlist);
    try environment.put("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
    configureUserPackageDiscovery(&compiler, &environment);
    try std.testing.expectEqualStrings("STD", compiler.user_package_allowlist.?);
}

test "select release register allocation only for its supported target" {
    try std.testing.expectEqual(Lower.Mode.release, lowerModeForTarget(.release, .macos_arm64));
    try std.testing.expectEqual(Lower.Mode.release, lowerModeForTarget(.release, .linux_arm64));
    try std.testing.expectEqual(Lower.Mode.debug, lowerModeForTarget(.release, .linux_x64));
    try std.testing.expectEqual(Lower.Mode.debug, lowerModeForTarget(.release, .windows_x64));
    try std.testing.expectEqual(Lower.Mode.debug, lowerModeForTarget(.debug, .macos_arm64));
}

test "run owns a stable mode-specific artifact below .silex" {
    const debug = try runArtifactPath(std.testing.allocator, .{
        .source_path = "Sources/Main.sx",
        .emit_ir = false,
        .mode = .debug,
        .cache = true,
    }, .macos_arm64);
    defer std.testing.allocator.free(debug);
    const release = try runArtifactPath(std.testing.allocator, .{
        .source_path = "Sources/Main.sx",
        .emit_ir = false,
        .mode = .release,
        .cache = true,
    }, .macos_arm64);
    defer std.testing.allocator.free(release);
    try std.testing.expect(std.mem.startsWith(u8, debug, ".silex/run/Main-macos-arm64-debug-"));
    try std.testing.expect(std.mem.startsWith(u8, release, ".silex/run/Main-macos-arm64-release-"));
    try std.testing.expect(!std.mem.eql(u8, debug, release));
}

test {
    _ = @import("Target.zig");
    _ = @import("Cli.zig");
    _ = @import("Arm64/Differential.zig");
    _ = @import("Arm64/Encoder.zig");
    _ = @import("Arm64/Instructions.zig");
    _ = @import("Arm64/Lower.zig");
    _ = @import("Arm64/Machine.zig");
    _ = @import("Arm64/Runner.zig");
    _ = @import("BorrowedReturnTests.zig");
    _ = @import("CallbackTests.zig");
    _ = @import("CascadeTests.zig");
    _ = @import("MacOS/CodeSignature.zig");
    _ = @import("MacOS/MachO.zig");
    _ = @import("Linux/Elf.zig");
    _ = @import("X64/Encoder.zig");
    _ = @import("X64/StackLayoutTests.zig");
    _ = @import("Windows/PE.zig");
    _ = @import("Optimize/Release.zig");
    _ = @import("Optimize/Slp.zig");
    _ = @import("Optimize/VectorCost.zig");
    _ = @import("Arm64/RegisterAllocation.zig");
    _ = @import("CompilationCache.zig");
    _ = @import("Composition.zig");
    _ = @import("CopyTests.zig");
    _ = @import("SnapshotTests.zig");
    _ = @import("EnumTests.zig");
    _ = @import("FixedArrayTests.zig");
    _ = @import("TupleTests.zig");
    _ = @import("DynamicListTests.zig");
    _ = @import("EmbeddedFilesTests.zig");
    _ = @import("CollectionMutationTests.zig");
    _ = @import("CollectionSliceTests.zig");
    _ = @import("ForIterationTests.zig");
    _ = @import("GenericTests.zig");
    _ = @import("MatchTests.zig");
    _ = @import("ScopeTests.zig");
    _ = @import("MapErrorTests.zig");
    _ = @import("MainResultTests.zig");
    _ = @import("MoveTests.zig");
    _ = @import("NamedArgumentTests.zig");
    _ = @import("MutexTests.zig");
    _ = @import("MutableReferenceTests.zig");
    _ = @import("DropCollectionTests.zig");
    _ = @import("NativeComposition.zig");
    _ = @import("NativeEffects.zig");
    _ = @import("Modules.zig");
    _ = @import("Numeric.zig");
    _ = @import("OptionalTests.zig");
    _ = @import("ResultTests.zig");
    _ = @import("ReflectionTests.zig");
    _ = @import("TryTests.zig");
    _ = @import("TypedResourceTests.zig");
    _ = @import("TestBlockTests.zig");
    _ = @import("TestDiscovery.zig");
    _ = @import("NativeTestRunner.zig");
    _ = @import("ViewTests.zig");
    _ = @import("ClassTests.zig");
    _ = @import("ProtocolTests.zig");
    _ = @import("ValueResourceTests.zig");
    _ = @import("PropertyTests.zig");
    _ = @import("ExtensionTests.zig");
    _ = @import("Packages.zig");
    _ = @import("Packages/ImplicitTests.zig");
    _ = @import("ReadReferenceTests.zig");
    _ = @import("RecursiveResourceTests.zig");
    _ = @import("ResourceTests.zig");
    _ = @import("Lexer.zig");
    _ = @import("LspTests.zig");
    _ = @import("MacOS/ExternalCallTests.zig");
    _ = @import("Parser.zig");
    _ = @import("Project.zig");
    _ = @import("Project/CoreTests.zig");
    _ = @import("Project/HierarchyTests.zig");
    _ = @import("Project/OwnerStorageTests.zig");
    _ = @import("Project/UninhabitedProtocolTests.zig");
    _ = @import("Project/ConstructorContextTests.zig");
    _ = @import("ProjectMigrationTests.zig");
    _ = @import("ProjectStructureTests.zig");
    _ = @import("Semantic/Analyzer.zig");
    _ = @import("Semantic/Tests.zig");
    _ = @import("Ir.zig");
    _ = @import("Interpreter.zig");
    _ = @import("Interface.zig");
    _ = @import("InteropTests.zig");
    _ = @import("Frontend.zig");
}
