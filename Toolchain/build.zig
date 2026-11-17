const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize: std.builtin.OptimizeMode = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size",
    ) orelse switch (b.release_mode) {
        .fast => .ReleaseFast,
        .safe => .ReleaseSafe,
        .small => .ReleaseSmall,
        .off, .any => .ReleaseFast,
    };

    const test_optimize = b.option(std.builtin.OptimizeMode, "test-optimize", "Optimization mode for compiler and LSP unit tests") orelse optimize;
    const test_stack_size: ?u64 = if (test_optimize == .Debug) 32 * 1024 * 1024 else null;

    // Unoptimized interpreter frames exceed 16 MiB at the 512-call guard.
    // Give the Debug bootstrap and its tests room to reach that same guard.
    const bootstrap_stack_size: ?u64 = if (optimize == .Debug) 32 * 1024 * 1024 else null;

    const package_version = manifestVersion();
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", package_version);

    const module = b.createModule(.{
        .root_source_file = b.path("Root.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addOptions("build_options", build_options);
    if (target.result.os.tag == .windows) {
        module.linkSystemLibrary("crypt32", .{});
        module.linkSystemLibrary("shell32", .{});
    }
    // These Mach-O payloads are embedded by both ARM64 backends. Keep their
    // instructions and ABI inside the common macOS/Windows baseline.
    const runtime_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .macos,
        .cpu_model = .baseline,
        .cpu_features_add = std.Target.aarch64.featureSet(&.{.reserve_x18}),
        .cpu_features_sub = std.Target.aarch64.featureSet(&.{
            .lse,
            .lse128,
            .lse2,
            .outline_atomics,
            .rcpc,
            .rcpc3,
            .rcpc_immo,
        }),
    });
    const runtime_linux_arm64_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
    });
    const windows_startup = b.addObject(.{
        .name = "silex-windows-startup",
        .root_module = b.createModule(.{
            .root_source_file = b.path("Runtime/WindowsStartup.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu, .cpu_model = .baseline }),
            .optimize = .ReleaseSmall,
        }),
    });
    const windows_startup_files = b.addWriteFiles();
    _ = windows_startup_files.addCopyFile(windows_startup.getEmittedBin(), "startup.obj");
    const windows_startup_import = windows_startup_files.add(
        "WindowsStartupObject.zig",
        "pub const object_bytes = @embedFile(\"startup.obj\");\n",
    );
    module.addAnonymousImport("windows_startup_object", .{ .root_source_file = windows_startup_import });
    const float_runtime_module = b.createModule(.{
        .root_source_file = b.path("Runtime/FloatFormat.zig"),
        .target = runtime_target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const float_runtime = b.addExecutable(.{
        .name = "silex-float-runtime",
        .root_module = float_runtime_module,
    });
    float_runtime.entry = .{ .symbol_name = "_silex_format_float" };
    const runtime_files = b.addWriteFiles();
    _ = runtime_files.addCopyFile(float_runtime.getEmittedBin(), "silex-float-runtime.macho");
    const runtime_module = runtime_files.add(
        "FloatRuntimeObject.zig",
        "pub const object_bytes = @embedFile(\"silex-float-runtime.macho\");\n",
    );
    module.addAnonymousImport("float_runtime_object", .{ .root_source_file = runtime_module });
    const float_runtime_linux_arm64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/FloatFormat.zig"),
        .target = runtime_linux_arm64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
    });
    const float_runtime_linux_arm64 = b.addExecutable(.{
        .name = "silex-float-runtime-linux-arm64",
        .root_module = float_runtime_linux_arm64_module,
    });
    float_runtime_linux_arm64.entry = .{ .symbol_name = "silex_format_float" };
    const float_runtime_linux_arm64_files = b.addWriteFiles();
    _ = float_runtime_linux_arm64_files.addCopyFile(float_runtime_linux_arm64.getEmittedBin(), "silex-float-runtime-linux-arm64.elf");
    const float_runtime_linux_arm64_import = float_runtime_linux_arm64_files.add(
        "FloatRuntimeLinuxArm64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-float-runtime-linux-arm64.elf\");\n",
    );
    module.addAnonymousImport("float_runtime_linux_arm64_object", .{ .root_source_file = float_runtime_linux_arm64_import });
    const float_runtime_x64_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });
    const float_runtime_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/FloatFormat.zig"),
        .target = float_runtime_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const float_runtime_x64 = b.addExecutable(.{
        .name = "silex-float-runtime-x64",
        .root_module = float_runtime_x64_module,
    });
    float_runtime_x64.entry = .{ .symbol_name = "silex_format_float" };
    const runtime_x64_files = b.addWriteFiles();
    _ = runtime_x64_files.addCopyFile(float_runtime_x64.getEmittedBin(), "silex-float-runtime-x64.elf");
    const runtime_x64_module = runtime_x64_files.add(
        "FloatRuntimeX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-float-runtime-x64.elf\");\n",
    );
    module.addAnonymousImport("float_runtime_x64_object", .{ .root_source_file = runtime_x64_module });
    const runtime_macos_x64_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .macos,
    });
    const float_runtime_macos_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/FloatFormat.zig"),
        .target = runtime_macos_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const float_runtime_macos_x64 = b.addExecutable(.{
        .name = "silex-float-runtime-macos-x64",
        .root_module = float_runtime_macos_x64_module,
    });
    float_runtime_macos_x64.entry = .{ .symbol_name = "_silex_format_float" };
    const float_runtime_macos_x64_files = b.addWriteFiles();
    _ = float_runtime_macos_x64_files.addCopyFile(float_runtime_macos_x64.getEmittedBin(), "silex-float-runtime-macos-x64.macho");
    const float_runtime_macos_x64_import = float_runtime_macos_x64_files.add(
        "FloatRuntimeMacOSX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-float-runtime-macos-x64.macho\");\n",
    );
    module.addAnonymousImport("float_runtime_macos_x64_object", .{ .root_source_file = float_runtime_macos_x64_import });
    const deep_copy_runtime_module = b.createModule(.{
        .root_source_file = b.path("Runtime/DeepCopy.zig"),
        .target = runtime_target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const deep_copy_runtime = b.addExecutable(.{
        .name = "silex-deep-copy-runtime",
        .root_module = deep_copy_runtime_module,
    });
    deep_copy_runtime.entry = .{ .symbol_name = "_silex_deep_copy_arm64" };
    const deep_copy_runtime_files = b.addWriteFiles();
    _ = deep_copy_runtime_files.addCopyFile(deep_copy_runtime.getEmittedBin(), "silex-deep-copy-runtime.macho");
    const deep_copy_runtime_import = deep_copy_runtime_files.add(
        "DeepCopyRuntimeObject.zig",
        "pub const object_bytes = @embedFile(\"silex-deep-copy-runtime.macho\");\n",
    );
    module.addAnonymousImport("deep_copy_runtime_object", .{ .root_source_file = deep_copy_runtime_import });
    const deep_copy_runtime_linux_arm64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/DeepCopy.zig"),
        .target = runtime_linux_arm64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
    });
    const deep_copy_runtime_linux_arm64 = b.addExecutable(.{
        .name = "silex-deep-copy-runtime-linux-arm64",
        .root_module = deep_copy_runtime_linux_arm64_module,
    });
    deep_copy_runtime_linux_arm64.entry = .{ .symbol_name = "silex_deep_copy_with_allocator" };
    const deep_copy_runtime_linux_arm64_files = b.addWriteFiles();
    _ = deep_copy_runtime_linux_arm64_files.addCopyFile(deep_copy_runtime_linux_arm64.getEmittedBin(), "silex-deep-copy-runtime-linux-arm64.elf");
    const deep_copy_runtime_linux_arm64_import = deep_copy_runtime_linux_arm64_files.add(
        "DeepCopyRuntimeLinuxArm64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-deep-copy-runtime-linux-arm64.elf\");\n",
    );
    module.addAnonymousImport("deep_copy_runtime_linux_arm64_object", .{ .root_source_file = deep_copy_runtime_linux_arm64_import });
    const deep_copy_runtime_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/DeepCopy.zig"),
        .target = float_runtime_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const deep_copy_runtime_x64 = b.addExecutable(.{
        .name = "silex-deep-copy-runtime-x64",
        .root_module = deep_copy_runtime_x64_module,
    });
    deep_copy_runtime_x64.entry = .{ .symbol_name = "silex_deep_copy_x64" };
    const deep_copy_runtime_x64_files = b.addWriteFiles();
    _ = deep_copy_runtime_x64_files.addCopyFile(deep_copy_runtime_x64.getEmittedBin(), "silex-deep-copy-runtime-x64.elf");
    const deep_copy_runtime_x64_import = deep_copy_runtime_x64_files.add(
        "DeepCopyRuntimeX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-deep-copy-runtime-x64.elf\");\n",
    );
    module.addAnonymousImport("deep_copy_runtime_x64_object", .{ .root_source_file = deep_copy_runtime_x64_import });
    const deep_copy_runtime_macos_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/DeepCopy.zig"),
        .target = runtime_macos_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const deep_copy_runtime_macos_x64 = b.addExecutable(.{
        .name = "silex-deep-copy-runtime-macos-x64",
        .root_module = deep_copy_runtime_macos_x64_module,
    });
    deep_copy_runtime_macos_x64.entry = .{ .symbol_name = "_silex_deep_copy_x64" };
    const deep_copy_runtime_macos_x64_files = b.addWriteFiles();
    _ = deep_copy_runtime_macos_x64_files.addCopyFile(deep_copy_runtime_macos_x64.getEmittedBin(), "silex-deep-copy-runtime-macos-x64.macho");
    const deep_copy_runtime_macos_x64_import = deep_copy_runtime_macos_x64_files.add(
        "DeepCopyRuntimeMacOSX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-deep-copy-runtime-macos-x64.macho\");\n",
    );
    module.addAnonymousImport("deep_copy_runtime_macos_x64_object", .{ .root_source_file = deep_copy_runtime_macos_x64_import });
    const cycle_runtime_module = b.createModule(.{
        .root_source_file = b.path("Runtime/CycleCollector.zig"),
        .target = runtime_target,
        .optimize = .ReleaseSmall,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const cycle_runtime = b.addExecutable(.{
        .name = "silex-cycle-runtime",
        .root_module = cycle_runtime_module,
    });
    cycle_runtime.entry = .{ .symbol_name = "_silex_cycle_arm64" };
    const cycle_runtime_files = b.addWriteFiles();
    _ = cycle_runtime_files.addCopyFile(cycle_runtime.getEmittedBin(), "silex-cycle-runtime.macho");
    const cycle_runtime_import = cycle_runtime_files.add(
        "CycleRuntimeObject.zig",
        "pub const object_bytes = @embedFile(\"silex-cycle-runtime.macho\");\n",
    );
    module.addAnonymousImport("cycle_runtime_object", .{ .root_source_file = cycle_runtime_import });
    const cycle_runtime_linux_arm64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/CycleCollector.zig"),
        .target = runtime_linux_arm64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
    });
    const cycle_runtime_linux_arm64 = b.addExecutable(.{
        .name = "silex-cycle-runtime-linux-arm64",
        .root_module = cycle_runtime_linux_arm64_module,
    });
    cycle_runtime_linux_arm64.entry = .{ .symbol_name = "silex_cycle" };
    const cycle_runtime_linux_arm64_files = b.addWriteFiles();
    _ = cycle_runtime_linux_arm64_files.addCopyFile(cycle_runtime_linux_arm64.getEmittedBin(), "silex-cycle-runtime-linux-arm64.elf");
    const cycle_runtime_linux_arm64_import = cycle_runtime_linux_arm64_files.add(
        "CycleRuntimeLinuxArm64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-cycle-runtime-linux-arm64.elf\");\n",
    );
    module.addAnonymousImport("cycle_runtime_linux_arm64_object", .{ .root_source_file = cycle_runtime_linux_arm64_import });
    const cycle_runtime_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/CycleCollector.zig"),
        .target = float_runtime_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const cycle_runtime_x64 = b.addExecutable(.{
        .name = "silex-cycle-runtime-x64",
        .root_module = cycle_runtime_x64_module,
    });
    cycle_runtime_x64.entry = .{ .symbol_name = "silex_cycle_x64" };
    const cycle_runtime_x64_files = b.addWriteFiles();
    _ = cycle_runtime_x64_files.addCopyFile(cycle_runtime_x64.getEmittedBin(), "silex-cycle-runtime-x64.elf");
    const cycle_runtime_x64_import = cycle_runtime_x64_files.add(
        "CycleRuntimeX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-cycle-runtime-x64.elf\");\n",
    );
    module.addAnonymousImport("cycle_runtime_x64_object", .{ .root_source_file = cycle_runtime_x64_import });
    const cycle_runtime_macos_x64_module = b.createModule(.{
        .root_source_file = b.path("Runtime/CycleCollector.zig"),
        .target = runtime_macos_x64_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    const cycle_runtime_macos_x64 = b.addExecutable(.{
        .name = "silex-cycle-runtime-macos-x64",
        .root_module = cycle_runtime_macos_x64_module,
    });
    cycle_runtime_macos_x64.entry = .{ .symbol_name = "_silex_cycle_x64" };
    const cycle_runtime_macos_x64_files = b.addWriteFiles();
    _ = cycle_runtime_macos_x64_files.addCopyFile(cycle_runtime_macos_x64.getEmittedBin(), "silex-cycle-runtime-macos-x64.macho");
    const cycle_runtime_macos_x64_import = cycle_runtime_macos_x64_files.add(
        "CycleRuntimeMacOSX64Object.zig",
        "pub const object_bytes = @embedFile(\"silex-cycle-runtime-macos-x64.macho\");\n",
    );
    module.addAnonymousImport("cycle_runtime_macos_x64_object", .{ .root_source_file = cycle_runtime_macos_x64_import });
    const executable = b.addExecutable(.{
        .name = "silex",
        .root_module = module,
        .version = std.SemanticVersion.parse(package_version) catch unreachable,
    });
    executable.stack_size = bootstrap_stack_size;
    b.installArtifact(executable);

    const run_command = b.addRunArtifact(executable);
    run_command.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_command.addArgs(args);
    const run_step = b.step("run", "Interpret a Silex source file");
    run_step.dependOn(&run_command.step);

    const benchmark_command = b.addSystemCommand(&.{"sh"});
    benchmark_command.addFileArg(b.path("Benchmarks/Native/run.sh"));
    benchmark_command.addArtifactArg(executable);
    benchmark_command.addDirectoryArg(b.path("Benchmarks/Native"));
    const benchmark_step = b.step("benchmark-native", "Compare native code with historical Clang -O2 and same-layout Clang -O3");
    benchmark_step.dependOn(&benchmark_command.step);

    const optimizer_oracle_module = b.createModule(.{
        .root_source_file = b.path("Tools/OptimizerOracle/Main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const optimizer_api_module = b.createModule(.{
        .root_source_file = b.path("Sources/OptimizerOracleApi.zig"),
        .target = target,
        .optimize = optimize,
    });
    optimizer_api_module.addOptions("build_options", build_options);
    optimizer_oracle_module.addImport("silex_optimizer_api", optimizer_api_module);
    const llvm_evaluation_module = b.createModule(.{
        .root_source_file = b.path("LlvmEvaluationRoot.zig"),
        .target = target,
        .optimize = optimize,
    });
    llvm_evaluation_module.addOptions("build_options", build_options);
    const llvm_evaluation = b.addExecutable(.{
        .name = "silex-llvm-evaluation",
        .root_module = llvm_evaluation_module,
    });
    const llvm_evaluation_install = b.addInstallArtifact(llvm_evaluation, .{});
    const llvm_format_runtime_module = b.createModule(.{
        .root_source_file = b.path("Tools/LlvmEvaluation/FormatRuntime.zig"),
        .target = runtime_target,
        .optimize = .ReleaseSmall,
        .pic = true,
        .strip = true,
        .unwind_tables = .none,
        .red_zone = false,
    });
    llvm_format_runtime_module.addAnonymousImport("format_core", .{
        .root_source_file = b.path("Runtime/FloatFormat.zig"),
    });
    const llvm_format_runtime = b.addObject(.{
        .name = "silex-llvm-format",
        .root_module = llvm_format_runtime_module,
    });
    const llvm_format_runtime_install = b.addInstallFileWithDir(
        llvm_format_runtime.getEmittedBin(),
        .lib,
        "silex-llvm-format.o",
    );
    const llvm_format_runtime_files = b.addWriteFiles();
    _ = llvm_format_runtime_files.addCopyFile(llvm_format_runtime.getEmittedBin(), "silex-llvm-format.o");
    const llvm_format_runtime_import = llvm_format_runtime_files.add(
        "LlvmFormatRuntimeObject.zig",
        "pub const object_bytes = @embedFile(\"silex-llvm-format.o\");\n",
    );
    module.addAnonymousImport("llvm_format_runtime_object", .{ .root_source_file = llvm_format_runtime_import });
    const llvm_evaluation_step = b.step("llvm-evaluation", "Build the explicitly selected experimental LLVM evaluation adapter");
    llvm_evaluation_step.dependOn(&llvm_evaluation_install.step);
    llvm_evaluation_step.dependOn(&llvm_format_runtime_install.step);

    const optimizer_oracle = b.addExecutable(.{
        .name = "silex-optimizer-oracle",
        .root_module = optimizer_oracle_module,
    });
    const optimizer_oracle_command = b.addRunArtifact(optimizer_oracle);
    optimizer_oracle_command.setCwd(b.path("../.."));
    optimizer_oracle_command.addArtifactArg(executable);
    optimizer_oracle_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    if (b.args) |args| optimizer_oracle_command.addArgs(args);
    const optimizer_oracle_step = b.step(
        "optimizer-oracle",
        "Verify, fuzz, or compare Silex optimization with LLVM",
    );
    optimizer_oracle_step.dependOn(&optimizer_oracle_command.step);

    const optimizer_gate_command = b.addRunArtifact(optimizer_oracle);
    optimizer_gate_command.setCwd(b.path("../.."));
    optimizer_gate_command.addArtifactArg(executable);
    optimizer_gate_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_gate_command.addArg("gate");
    const optimizer_gate_step = b.step(
        "optimizer-gate",
        "Run the complete semantic, native, LLVM, and benchmark optimizer gate",
    );
    optimizer_gate_step.dependOn(&optimizer_gate_command.step);

    const optimizer_oracle_tests = b.addTest(.{
        .root_module = optimizer_oracle_module,
        .test_runner = .{
            .path = b.path("OptimizerOracleTestRunner.zig"),
            .mode = .simple,
        },
    });
    const optimizer_oracle_test_command = b.addRunArtifact(optimizer_oracle_tests);
    optimizer_oracle_test_command.setCwd(b.path(""));
    const optimizer_oracle_test_step = b.step(
        "test-optimizer-oracle",
        "Run optimizer-oracle unit and differential tests",
    );
    optimizer_oracle_test_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_gate_step.dependOn(&optimizer_oracle_test_command.step);

    const optimizer_admission_command = b.addRunArtifact(optimizer_oracle);
    optimizer_admission_command.setCwd(b.path("../.."));
    optimizer_admission_command.addArtifactArg(executable);
    optimizer_admission_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    if (b.args) |args| optimizer_admission_command.addArgs(args);
    const optimizer_admission_step = b.step(
        "optimizer-admission",
        "Audit or classify changes with the permanent optimizer admission matrix",
    );
    optimizer_admission_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_admission_step.dependOn(&optimizer_admission_command.step);

    const optimizer_admission_quick_command = b.addRunArtifact(optimizer_oracle);
    optimizer_admission_quick_command.setCwd(b.path("../.."));
    optimizer_admission_quick_command.addArtifactArg(executable);
    optimizer_admission_quick_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_admission_quick_command.addArg("admission-quick");
    const optimizer_admission_quick_step = b.step(
        "optimizer-admission-quick",
        "Run the autonomous per-commit optimizer correctness and structure gate",
    );
    optimizer_admission_quick_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_admission_quick_step.dependOn(&optimizer_admission_quick_command.step);

    const optimizer_parity_gate_command = b.addRunArtifact(optimizer_oracle);
    optimizer_parity_gate_command.setCwd(b.path("../.."));
    optimizer_parity_gate_command.addArtifactArg(executable);
    optimizer_parity_gate_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_parity_gate_command.addArg("parity-gate");
    const optimizer_parity_gate_step = b.step(
        "optimizer-parity-gate",
        "Run the blocking optimizer parity closure and qualified comparison",
    );
    optimizer_parity_gate_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_parity_gate_step.dependOn(&optimizer_parity_gate_command.step);

    const optimizer_robustness_quick_command = b.addRunArtifact(optimizer_oracle);
    optimizer_robustness_quick_command.setCwd(b.path("../.."));
    optimizer_robustness_quick_command.addArtifactArg(executable);
    optimizer_robustness_quick_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_robustness_quick_command.addArg("robustness-quick");
    const optimizer_robustness_quick_step = b.step(
        "optimizer-robustness-quick",
        "Run deterministic pairwise, triplet, negative, and sampled native robustness cases",
    );
    optimizer_robustness_quick_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_robustness_quick_step.dependOn(&optimizer_robustness_quick_command.step);

    const optimizer_robustness_qualified_command = b.addRunArtifact(optimizer_oracle);
    optimizer_robustness_qualified_command.setCwd(b.path("../.."));
    optimizer_robustness_qualified_command.addArtifactArg(executable);
    optimizer_robustness_qualified_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_robustness_qualified_command.addArg("robustness-qualified");
    const optimizer_robustness_qualified_step = b.step(
        "optimizer-robustness-qualified",
        "Run the qualified adversarial optimizer robustness campaign",
    );
    optimizer_robustness_qualified_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_robustness_qualified_step.dependOn(&optimizer_robustness_qualified_command.step);

    const optimizer_robustness_soak_command = b.addRunArtifact(optimizer_oracle);
    optimizer_robustness_soak_command.setCwd(b.path("../.."));
    optimizer_robustness_soak_command.addArtifactArg(executable);
    optimizer_robustness_soak_command.addDirectoryArg(b.path("Benchmarks/Optimizer"));
    optimizer_robustness_soak_command.addArg("robustness-soak");
    const optimizer_robustness_soak_step = b.step(
        "optimizer-robustness-soak",
        "Repeat the adversarial optimizer plan across deterministic seed windows",
    );
    optimizer_robustness_soak_step.dependOn(&optimizer_oracle_test_command.step);
    optimizer_robustness_soak_step.dependOn(&optimizer_robustness_soak_command.step);

    const progress_probe = b.addExecutable(.{
        .name = "silex-progress-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("Tools/CliProgressProbe.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "cli_progress", .module = b.createModule(.{
                .root_source_file = b.path("Sources/CliProgress.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }) }},
        }),
    });
    const progress_test_command = b.addSystemCommand(&.{"python3"});
    progress_test_command.addFileArg(b.path("Tools/VerifyCliProgress.py"));
    progress_test_command.addArtifactArg(progress_probe);
    const progress_test_step = b.step("test-cli-progress", "Verify progress animation and diagnostics in POSIX terminals");
    progress_test_step.dependOn(&progress_test_command.step);

    // Native C call sites belong to the test harness, never the CLI module.
    const test_module = b.createModule(.{
        .root_source_file = b.path("Root.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    for (module.import_table.keys(), module.import_table.values()) |name, imported| test_module.addImport(name, imported);
    const native_probe_tools = b.addOptions();
    native_probe_tools.addOption(bool, "emit_native_probes", b.option(bool, "emit-native-probes", "Build native scalar-cache probes with the unit regression") orelse false);
    native_probe_tools.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    test_module.addOptions("native_probe_tools", native_probe_tools);
    if (target.result.os.tag == .windows) {
        test_module.linkSystemLibrary("crypt32", .{});
        test_module.linkSystemLibrary("shell32", .{});
    }
    test_module.addCSourceFile(.{ .file = b.path("Sources/CallbackAbiOracle.c"), .flags = &.{"-std=c11"} });
    const tests = b.addTest(.{ .root_module = test_module });
    tests.stack_size = test_stack_size;
    const test_command = b.addRunArtifact(tests);
    test_command.setCwd(b.path(""));
    const callback_flow_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "callback" } });
    callback_flow_tests.stack_size = test_stack_size;
    const callback_flow_command = b.addRunArtifact(callback_flow_tests);
    callback_flow_command.setCwd(b.path(""));
    b.step("test-callback-flow", "Verify callback provenance and abstract-memory snapshots").dependOn(&callback_flow_command.step);
    const verification_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "verifier", "pass verification", "IR validation", "write deterministic typed IR", "Debug preparation" } });
    verification_tests.stack_size = test_stack_size;
    const verification_command = b.addRunArtifact(verification_tests);
    verification_command.setCwd(b.path(""));
    b.step("test-ir-verification", "Verify optimizer checks and temporary ownership").dependOn(&verification_command.step);
    const debug_copy_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "Debug preparation", "Debug register", "Debug copy cleanup", "copy demand", "stack copies forward", "stack forwarding", "aggregate copy" } });
    debug_copy_tests.stack_size = test_stack_size;
    const debug_copy_command = b.addRunArtifact(debug_copy_tests);
    debug_copy_command.setCwd(b.path(""));
    b.step("test-debug-copies", "Verify Debug stack copy cleanup and diagnostic provenance").dependOn(&debug_copy_command.step);
    // Shared compilation work and retention must remain covered on every host,
    // including the active-alias oracle omitted by the former narrow filter.
    const local_compilation_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "Windows startup", "backend input", "IR validation", "write deterministic typed IR", "Debug copy cleanup", "stack copies forward", "stack forwarding", "cache key", "artifact keys", "compiler generation", "working set", "rolling retention", "corrupt cache", "materialized executable" } });
    local_compilation_tests.stack_size = test_stack_size;
    const local_compilation_command = b.addRunArtifact(local_compilation_tests);
    local_compilation_command.setCwd(b.path(""));
    b.step("test-fast-local-compilation", "Verify shared compilation work and bounded local cache").dependOn(&local_compilation_command.step);
    const local_compilation_install = b.addInstallArtifact(local_compilation_tests, .{
        .dest_sub_path = if (target.result.os.tag == .windows) "silex-local-compilation-tests.exe" else "silex-local-compilation-tests",
    });
    b.step("build-local-compilation-tests", "Build the shared compilation guards for native execution on another host").dependOn(&local_compilation_install.step);
    const rounded_float_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "rounded floating conversion", "native rounded conversion" } });
    rounded_float_tests.stack_size = test_stack_size;
    const rounded_float_command = b.addRunArtifact(rounded_float_tests);
    rounded_float_command.setCwd(b.path(""));
    b.step("test-rounded-floats", "Verify explicit floating rounding and exact conversion guards").dependOn(&rounded_float_command.step);
    const callback_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "C callback ABI" } });
    callback_tests.stack_size = test_stack_size;
    const callback_command = b.addRunArtifact(callback_tests);
    callback_command.setCwd(b.path(""));
    b.step("test-callback-abi", "Verify C callback entries against native ABI oracles").dependOn(&callback_command.step);
    const coalesce_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "coalescing collection" } });
    coalesce_tests.stack_size = test_stack_size;
    const coalesce_command = b.addRunArtifact(coalesce_tests);
    coalesce_command.setCwd(b.path(""));
    const coalesce_step = b.step("test-coalesce-collections", "Verify contextual collection fallbacks and completion");
    coalesce_step.dependOn(&coalesce_command.step);
    const default_scope_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "parameter defaults" } });
    default_scope_tests.stack_size = test_stack_size;
    const default_scope_command = b.addRunArtifact(default_scope_tests);
    default_scope_command.setCwd(b.path(""));
    b.step("test-default-scopes", "Verify declaration scope for parameter defaults").dependOn(&default_scope_command.step);
    const protocol_contract_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "generic protocol calls" } });
    protocol_contract_tests.stack_size = test_stack_size;
    const protocol_contract_command = b.addRunArtifact(protocol_contract_tests);
    protocol_contract_command.setCwd(b.path(""));
    b.step("test-protocol-contracts", "Verify constrained access to hidden protocol implementations").dependOn(&protocol_contract_command.step);
    const protocol_receiver_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "protocol class receivers" } });
    protocol_receiver_tests.stack_size = test_stack_size;
    const protocol_receiver_command = b.addRunArtifact(protocol_receiver_tests);
    protocol_receiver_command.setCwd(b.path(""));
    b.step("test-protocol-receivers", "Verify protocol receiver identity, lifetime and value writeback").dependOn(&protocol_receiver_command.step);
    const protocol_default_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "protocol defaults" } });
    protocol_default_tests.stack_size = test_stack_size;
    const protocol_default_command = b.addRunArtifact(protocol_default_tests);
    protocol_default_command.setCwd(b.path(""));
    b.step("test-protocol-defaults", "Verify nominal protocol default implementations").dependOn(&protocol_default_command.step);
    const protocol_default_cli = b.addSystemCommand(&.{"python3"});
    protocol_default_cli.addFileArg(b.path("Tools/VerifyProtocolDefaults.py"));
    protocol_default_cli.addArtifactArg(executable);
    protocol_default_cli.addDirectoryArg(b.path(".."));
    protocol_default_cli.setCwd(b.path("../.."));
    protocol_default_cli.setEnvironmentVariable("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
    b.step("test-protocol-default-cli", "Verify protocol defaults through native and interpreter CLI").dependOn(&protocol_default_cli.step);
    const result_call_tests = b.addTest(.{ .root_module = test_module, .filters = &.{ "test_0", "result call policy" } });
    result_call_tests.stack_size = test_stack_size;
    const result_call_command = b.addRunArtifact(result_call_tests);
    result_call_command.setCwd(b.path(""));
    b.step("test-result-calls", "Verify ordinary and captured Result calls").dependOn(&result_call_command.step);
    const result_call_cli_command = b.addSystemCommand(&.{"python3"});
    result_call_cli_command.addFileArg(b.path("Tools/VerifyResultCalls.py"));
    result_call_cli_command.addArtifactArg(executable);
    result_call_cli_command.addDirectoryArg(b.path(".."));
    result_call_cli_command.setCwd(b.path("../.."));
    result_call_cli_command.setEnvironmentVariable("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
    b.step("test-result-call-cli", "Verify Result calls in interpreter and native Debug/Release").dependOn(&result_call_cli_command.step);

    const semantic_cache_command = b.addSystemCommand(&.{"python3"});
    semantic_cache_command.addFileArg(b.path("Tools/VerifySemanticPackageCache.py"));
    semantic_cache_command.addArtifactArg(executable);
    semantic_cache_command.setCwd(b.path("../.."));
    b.step("test-semantic-package-cache", "Verify semantic package IR reuse across source edits").dependOn(&semantic_cache_command.step);

    const debug_cache_command = b.addSystemCommand(&.{"python3"});
    debug_cache_command.addFileArg(b.path("Tools/VerifyDebugMachineCache.py"));
    debug_cache_command.addArtifactArg(executable);
    debug_cache_command.setCwd(b.path("../.."));
    b.step("test-debug-machine-cache", "Verify reuse of prepared Debug machine functions").dependOn(&debug_cache_command.step);

    const test_case_lifetime_command = b.addSystemCommand(&.{"python3"});
    test_case_lifetime_command.addFileArg(b.path("Tools/VerifyTestCaseLifetime.py"));
    test_case_lifetime_command.addArtifactArg(executable);
    test_case_lifetime_command.addDirectoryArg(b.path(".."));
    test_case_lifetime_command.setCwd(b.path("../.."));
    b.step("test-case-lifetime-cli", "Verify native test failures preserve output and continuation").dependOn(&test_case_lifetime_command.step);
    const stack_window_tests = b.addTest(.{
        .root_module = module,
        // Keep unnamed import tests reachable as well as the regression.
        .filters = &.{ "test_0", "cycle context" },
    });
    stack_window_tests.stack_size = test_stack_size;
    const stack_window_command = b.addRunArtifact(stack_window_tests);
    stack_window_command.setCwd(b.path(""));
    b.step("test-arm64-stack-window", "Verify the ARM64 runtime stack window boundary").dependOn(&stack_window_command.step);
    const long_guard_tests = b.addTest(.{
        .root_module = module,
        .filters = &.{ "test_0", "failure guard", "omit status checks" },
    });
    long_guard_tests.stack_size = test_stack_size;
    const long_guard_command = b.addRunArtifact(long_guard_tests);
    long_guard_command.setCwd(b.path(""));
    b.step("test-arm64-long-guards", "Verify ARM64 failure handlers beyond one MiB").dependOn(&long_guard_command.step);
    const deep_copy_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("Runtime/DeepCopy.zig"),
            .target = runtime_target,
            .optimize = .Debug,
        }),
    });
    const deep_copy_test_command = b.addRunArtifact(deep_copy_tests);
    const cycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("Runtime/CycleCollector.zig"),
            .target = runtime_target,
            .optimize = .Debug,
        }),
    });
    const cycle_test_command = b.addRunArtifact(cycle_tests);
    const llvm_cycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("Tools/LlvmEvaluation/CycleRuntime.zig"),
            .target = runtime_target,
            .optimize = .Debug,
            .link_libc = true,
        }),
    });
    const llvm_cycle_test_command = b.addRunArtifact(llvm_cycle_tests);
    const language_test_command = b.addRunArtifact(executable);
    // Toolchain-owned language tests are hermetic: a user's live package links
    // must not extend their package graph or make the same commit nondeterministic.
    language_test_command.setEnvironmentVariable("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
    language_test_command.setCwd(b.path("../.."));
    language_test_command.addArg("test");
    language_test_command.addDirectoryArg(b.path("../Tests"));
    language_test_command.addArgs(&.{ "--backend", "native" });
    // Language validation shares the Spec/workspace-root package graph and
    // must not create a second project cache under Silex/Toolchain.
    language_test_command.addArg("--nocache");
    const language_test_step = b.step("test-language", "Run executable Silex language tests");
    language_test_step.dependOn(&language_test_command.step);

    const test_step = b.step("test", "Run compiler and Silex language tests");
    test_step.dependOn(&test_command.step);
    test_step.dependOn(&result_call_cli_command.step);
    test_step.dependOn(&semantic_cache_command.step);
    test_step.dependOn(&debug_cache_command.step);
    test_step.dependOn(&test_case_lifetime_command.step);
    test_step.dependOn(&deep_copy_test_command.step);
    test_step.dependOn(&cycle_test_command.step);
    test_step.dependOn(&llvm_cycle_test_command.step);
    test_step.dependOn(&language_test_command.step);

    var native_math_validation: ?*std.Build.Step = null;
    if (target.result.os.tag == .macos and target.result.cpu.arch == .aarch64 and
        b.graph.host.result.os.tag == .macos and b.graph.host.result.cpu.arch == .aarch64)
    {
        // This fixture needs the real Mach-O import linker; Runner.invoke
        // intentionally executes images without resolving external call sites.
        const native_math_debug = b.addRunArtifact(executable);
        native_math_debug.setEnvironmentVariable("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
        native_math_debug.setCwd(b.path("../.."));
        native_math_debug.addArg("run");
        native_math_debug.addFileArg(b.path("Benchmarks/Native/MathCallResidence.sx"));
        native_math_debug.addArgs(&.{ "--backend", "native", "--debug", "--nocache" });
        const native_math_release = b.addRunArtifact(executable);
        native_math_release.setEnvironmentVariable("SILEX_USER_PACKAGE_ALLOWLIST", "STD");
        native_math_release.setCwd(b.path("../.."));
        native_math_release.addArg("run");
        native_math_release.addFileArg(b.path("Benchmarks/Native/MathCallResidence.sx"));
        native_math_release.addArgs(&.{ "--backend", "native", "--release", "--nocache" });
        native_math_release.step.dependOn(&native_math_debug.step);
        const native_math_step = b.step("test-native-math-calls", "Verify linked ARM64 math calls in Debug and Release");
        native_math_step.dependOn(&native_math_release.step);
        native_math_validation = &native_math_release.step;
        test_step.dependOn(&native_math_release.step);
    }

    const lsp_test_module = b.createModule(.{
        .root_source_file = b.path("Sources/LspTests.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    lsp_test_module.addOptions("build_options", build_options);
    lsp_test_module.addOptions("native_probe_tools", native_probe_tools);
    const native_callback_completion_tests = b.addTest(.{ .root_module = lsp_test_module, .filters = &.{ "test_0", "C callback completion", "terminal member expression from its static type" } });
    native_callback_completion_tests.stack_size = test_stack_size;
    const native_callback_completion_command = b.addRunArtifact(native_callback_completion_tests);
    native_callback_completion_command.setCwd(b.path(""));
    b.step("test-callback-completion", "Verify native callback references and indirect call argument completion").dependOn(&native_callback_completion_command.step);
    const coalesce_completion_tests = b.addTest(.{ .root_module = lsp_test_module, .filters = &.{ "test_0", "coalescing collection" } });
    coalesce_completion_tests.stack_size = test_stack_size;
    const coalesce_completion_command = b.addRunArtifact(coalesce_completion_tests);
    coalesce_completion_command.setCwd(b.path(""));
    coalesce_completion_command.step.dependOn(&coalesce_command.step);
    coalesce_step.dependOn(&coalesce_completion_command.step);
    const protocol_completion_tests = b.addTest(.{ .root_module = lsp_test_module, .filters = &.{ "test_0", "protocol defaults" } });
    protocol_completion_tests.stack_size = test_stack_size;
    const protocol_completion_command = b.addRunArtifact(protocol_completion_tests);
    protocol_completion_command.setCwd(b.path(""));
    b.step("test-protocol-default-completion", "Verify completion of default protocol methods").dependOn(&protocol_completion_command.step);

    const lsp_admission_module = b.createModule(.{
        .root_source_file = b.path("Sources/LspAdmissionTests.zig"),
        // Admission executes during installation, including cross-builds.
        .target = b.graph.host,
        .optimize = test_optimize,
    });
    lsp_admission_module.addOptions("build_options", build_options);
    const lsp_admission_tests = b.addTest(.{ .root_module = lsp_admission_module });
    lsp_admission_tests.stack_size = test_stack_size;
    const lsp_admission_command = b.addRunArtifact(lsp_admission_tests);
    lsp_admission_command.setCwd(b.path(""));
    const lsp_admission_step = b.step("test-lsp-admission", "Run the host completion admission used by installation");
    lsp_admission_step.dependOn(&lsp_admission_command.step);
    // Default builds must reject structural or clean-matrix completion gaps.
    // The heavier deterministic mutation campaign remains in LspTests and is
    // therefore mandatory in the ordinary `check`/`silex-dev test` portal.
    b.getInstallStep().dependOn(&lsp_admission_command.step);

    const lsp_tests = b.addTest(.{ .root_module = lsp_test_module });
    lsp_tests.stack_size = test_stack_size;
    const lsp_test_command = b.addRunArtifact(lsp_tests);
    lsp_test_command.setCwd(b.path(""));
    const lsp_test_step = b.step("test-lsp", "Run the language-server contract tests");
    lsp_test_step.dependOn(&lsp_test_command.step);
    const lsp_completion_gate_step = b.step(
        "check-lsp-completion",
        "Run the autonomous exhaustive completion admission gate",
    );
    lsp_completion_gate_step.dependOn(&lsp_test_command.step);

    const lsp_completion_audit_module = b.createModule(.{
        .root_source_file = b.path("Tools/LspCompletionAudit/Main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    const lsp_audit_api_module = b.createModule(.{
        .root_source_file = b.path("Sources/LspAuditApi.zig"),
    });
    lsp_audit_api_module.addOptions("build_options", build_options);
    lsp_completion_audit_module.addImport("silex_lsp_audit", lsp_audit_api_module);
    const lsp_completion_audit = b.addExecutable(.{
        .name = "silex-lsp-completion-audit",
        .root_module = lsp_completion_audit_module,
    });
    const lsp_completion_audit_command = b.addRunArtifact(lsp_completion_audit);
    if (b.args) |args| lsp_completion_audit_command.addArgs(args);
    const lsp_completion_audit_step = b.step(
        "audit-lsp-completion",
        "Qualify the completion corpus in a Silex workspace",
    );
    lsp_completion_audit_step.dependOn(&lsp_completion_audit_command.step);

    const lsp_completion_benchmark_module = b.createModule(.{
        .root_source_file = b.path("Tools/LspCompletionBenchmark/Main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    lsp_completion_benchmark_module.addOptions("build_options", build_options);
    const lsp_benchmark_api_module = b.createModule(.{
        .root_source_file = b.path("Sources/LspBenchmarkApi.zig"),
    });
    lsp_benchmark_api_module.addOptions("build_options", build_options);
    lsp_completion_benchmark_module.addImport("silex_lsp", lsp_benchmark_api_module);
    const lsp_completion_benchmark = b.addExecutable(.{
        .name = "silex-lsp-completion-benchmark",
        .root_module = lsp_completion_benchmark_module,
    });
    const lsp_completion_benchmark_command = b.addRunArtifact(lsp_completion_benchmark);
    lsp_completion_benchmark_command.addDirectoryArg(b.path("Benchmarks/LspCompletion/Fixture"));
    if (b.args) |args| lsp_completion_benchmark_command.addArgs(args);
    const lsp_completion_benchmark_step = b.step(
        "benchmark-lsp-completion",
        "Measure fresh, warm, and edited-overlay completion requests",
    );
    lsp_completion_benchmark_step.dependOn(&lsp_completion_benchmark_command.step);

    const check_step = b.step("check", "Build and test the toolchain");
    // Validation must never replace the compiler used by `silex` or Zed.
    // The language-test command already builds this executable in the
    // requested mode without installing it into zig-out/bin.
    check_step.dependOn(&test_command.step);
    check_step.dependOn(&result_call_cli_command.step);
    check_step.dependOn(&semantic_cache_command.step);
    check_step.dependOn(&debug_cache_command.step);
    check_step.dependOn(&test_case_lifetime_command.step);
    check_step.dependOn(&deep_copy_test_command.step);
    check_step.dependOn(&cycle_test_command.step);
    check_step.dependOn(&llvm_cycle_test_command.step);
    check_step.dependOn(&language_test_command.step);
    check_step.dependOn(lsp_completion_gate_step);
    check_step.dependOn(optimizer_admission_quick_step);
    if (native_math_validation) |validation| check_step.dependOn(validation);
}

fn manifestVersion() []const u8 {
    const manifest = @embedFile("build.zig.zon");
    const prefix = ".version = \"";
    const start = (std.mem.indexOf(u8, manifest, prefix) orelse
        @panic("build.zig.zon must declare .version")) + prefix.len;
    const end = std.mem.indexOfScalarPos(u8, manifest, start, '"') orelse
        @panic("build.zig.zon contains an invalid .version");
    return manifest[start..end];
}
