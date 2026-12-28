#!/usr/bin/env python3
"""LLVM executable-cache regression; run from SilexProject with a built CLI.

Uses the shared workspace cache and temporary source/output files. Requires the
managed LLVM tools on macOS ARM64. Assertions concern work skipped and program
output, never a machine-dependent duration threshold.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile


def verify_shared_functions(compiler):
    """Different entries must reuse a common module, including Debug bodies."""
    with tempfile.TemporaryDirectory(prefix="silex-shared-functions-") as directory:
        root = Path(directory)
        helper = root / "Shared.sx"
        helper.write_text("public func answer() int { return 73 }\n")
        first, second = root / "First.sx", root / "Second.sx"
        body = "use Module.Shared.answer\nfunc main() { print(answer()) }\n"
        first.write_text(body)
        second.write_text(body)
        trace, executable = root / "trace.json", root / "program"
        env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace),
                   SILEX_USER_PACKAGE_ALLOWLIST="STD")
        for source, expected, shared in [(first, "73", False), (second, "73", True)]:
            result = subprocess.run([str(compiler), "compile", str(source),
                                     "--backend", "llvm", "--debug", "-o", str(executable)],
                                    env=env, capture_output=True, text=True, check=True)
            assert not result.stdout and not result.stderr, result
            report = json.loads(trace.read_text())
            assert report["cache_result"] == "miss", report
            if shared:
                # Only the new source main and its process entry may differ.
                assert report["metrics"]["llvm_units_compiled"] <= 2, report
                assert report["metrics"]["llvm_functions_reused"] > 2, report
            output = subprocess.run([str(executable)], capture_output=True, text=True, check=True)
            assert output.stdout.strip() == expected and not output.stderr, output
        # A cache hit must not conceal an edited dependency.
        helper.write_text("public func answer() int { return 74 }\n")
        subprocess.run([str(compiler), "compile", str(second), "--backend", "llvm",
                        "--debug", "-o", str(executable)], env=env, check=True)
        report = json.loads(trace.read_text())
        assert report["metrics"]["llvm_units_compiled"] == 1, report
        output = subprocess.run([str(executable)], capture_output=True, text=True, check=True)
        assert output.stdout.strip() == "74" and not output.stderr, output
        print("shared module reused across entries; edited callee rebuilt independently", flush=True)


def verify_parallel_sources(compiler):
    """Cover both the speculative miss and a full hit on a large index."""
    with tempfile.TemporaryDirectory(prefix="silex-indexed-") as directory:
        root = Path(directory)
        (root / "Package.json").write_text('{"sources":"."}\n')
        source = root / "Main.sx"
        helper = root / "Helper.sx"
        source.write_text("use Module.Helper.answer\nfunc main() { print(answer()) }\n")
        helper.write_text("public func answer() int { return 41 }\n")
        for index in range(260):
            unused = root / f"Extra{index}.sx"
            unused.write_text("public func other() int { return 1 }\n")
        trace, program = root / "trace.json", root / "program"
        env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace),
                   SILEX_USER_PACKAGE_ALLOWLIST="STD")

        def build(workers, state, expected):
            env["SILEX_COMPILATION_WORKERS"] = str(workers)
            cmd = [str(compiler), "compile", str(source), "--release", "-o", str(program)]
            subprocess.run(cmd, check=True, env=env)
            report = json.loads(trace.read_text())
            assert report["cache_result"] == state, report
            assert report["metrics"]["dependency_files"] >= 261 or state == "hit_before_frontend"
            assert subprocess.check_output([str(program)]).strip() == str(expected).encode()
            cached = program.read_bytes()
            subprocess.run(cmd + ["--nocache"], check=True, env=env)
            assert cached == program.read_bytes()
            return report["metrics"]

        build(1, "miss", 41)
        build(4, "hit_before_frontend", 41)
        for file, old, new, result in [(helper, "41", "42", 42), (unused, "1", "2", 42)]:
            stat = file.stat()
            file.write_text(file.read_text().replace(old, new))
            os.utime(file, ns=(stat.st_atime_ns, stat.st_mtime_ns))
            metrics = build(4, "miss", result)
            if file == unused:
                assert metrics["discovery_reused"]
                assert metrics["input_digests_reused"] == metrics["dependency_files"]
            build(1, "hit_before_frontend", result)
        helper.write_text("public func answer() int { return 43 }\n")
        unused.unlink()
        build(4, "miss", 43)
        build(4, "hit_before_frontend", 43)
        print("parallel validation preserves indexed contents and dependency edits", flush=True)


def verify_parallel_discovery(compiler):
    """Resolve linked roots again after edits and keep diagnostics in graph order."""
    with tempfile.TemporaryDirectory(prefix="silex-discovery-") as directory:
        root = Path(directory)
        links = root / ".silex" / "links"
        links.mkdir(parents=True)
        source = root / "Main.sx"
        source.write_text("use P00.answer\nfunc main() { print(answer()) }\n")
        for index in range(16):
            name = f"P{index:02}"
            package = root / name
            module = package / "Module"
            module.mkdir(parents=True)
            (links / f"{name}.json").write_text(json.dumps({"path": str(package)}))
            (package / "Package.json").write_text(json.dumps({"name": name, "version": "1.0.0"}))
            # Reach the read-ahead threshold with real catalog fragments.
            for part in range(16):
                (module / f"@Part{part}.sx").write_text("")
        helper = root / "P00" / "Module" / "@Part0.sx"
        trace, program = root / "trace.json", root / "program"
        env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace),
                   SILEX_USER_PACKAGE_ALLOWLIST="STD")
        cmd = [str(compiler), "compile", str(source), "--release", "-o", str(program)]

        def build(workers, state, expected):
            env["SILEX_COMPILATION_WORKERS"] = str(workers)
            subprocess.run(cmd, check=True, env=env)
            report = json.loads(trace.read_text())
            assert report["cache_result"] == state, report
            assert subprocess.check_output([str(program)]).strip() == expected
            return program.read_bytes()

        helper.write_text("public func answer() int { return 73 }\n")
        assert build(4, "miss", b"73") == build(1, "hit_before_frontend", b"73")
        helper.write_text("public func answer() int { return 74 }\n")
        assert build(1, "miss", b"74") == build(4, "hit_before_frontend", b"74")
        helper.write_text("public func answer() int { return 75 }\n")
        source.write_text(source.read_text() + "\n")
        edited = build(8, "miss", b"75")
        assert edited == build(1, "hit_before_frontend", b"75")
        subprocess.run(cmd + ["--nocache"], check=True, env=env)
        assert edited == program.read_bytes()
        # A failed startup resolution must not authorize the old executable
        # or replace the normal diagnostic with a speculative one.
        manifest = root / "Package.json"
        manifest.write_text('{"name":')
        diagnostics = []
        for workers, flags in ((1, ["--nocache"]), (1, []), (4, []), (5, []), (8, [])):
            env["SILEX_COMPILATION_WORKERS"] = str(workers)
            result = subprocess.run(cmd + flags, capture_output=True, env=env)
            assert result.returncode > 0 and result.stderr, result
            diagnostics.append(result.stderr)
        assert len(set(diagnostics)) == 1, diagnostics
        manifest.unlink()
        assert edited == build(3, "hit_before_frontend", b"75")
        assert edited == build(2, "hit_before_frontend", b"75")
        assert edited == build(8, "hit_before_frontend", b"75")
        source.write_text(source.read_text() + "\n")
        for line, package in enumerate(("P02", "P10"), start=1):
            (root / package / "Module" / "@Part1.sx").write_text("\n" * line + "contribute {\n")
        errors = []
        for workers in (1, 4, 8):
            env["SILEX_COMPILATION_WORKERS"] = str(workers)
            result = subprocess.run(cmd, capture_output=True, env=env)
            assert result.returncode > 0 and b":2:12:" in result.stderr and b"contribute" in result.stderr, result
            errors.append(result.stderr)
        assert len(set(errors)) == 1
        print("parallel discovery preserves linked roots and catalog diagnostics", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    args = parser.parse_args()
    compiler = args.compiler.resolve(strict=True)
    verify_parallel_discovery(compiler)
    verify_parallel_sources(compiler)
    verify_shared_functions(compiler)
    with tempfile.TemporaryDirectory(prefix="silex-cli-cache-") as directory:
        root = Path(directory)
        source = root / "Main.sx"
        source.write_text('func main() { print(41) }\n')
        trace = root / "trace.json"
        executable = root / "program"
        env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace),
                   SILEX_USER_PACKAGE_ALLOWLIST="STD")

        def compile_case(label, expected, backend="llvm", mode="release", extra=()):
            result = subprocess.run([str(compiler), "compile", str(source),
                                     "--backend", backend, "--" + mode,
                                     "-o", str(executable), *extra],
                                    env=env, capture_output=True, text=True)
            assert result.returncode == 0, (label, result.stderr)
            assert not result.stdout and not result.stderr, result
            report = json.loads(trace.read_text())
            assert report["cache_result"] == expected, (label, report)
            if expected == "hit_before_frontend":
                for phase in ("frontend_total", "optimization", "lowering", "emission", "linking"):
                    assert next(p for p in report["phases"] if p["name"] == phase)["invocations"] == 0, (label, phase, report)
            output = subprocess.run([str(executable)], capture_output=True, text=True, check=True)
            assert output.stdout.strip() == str(value), (label, output)
            print(label + ": " + expected, flush=True)
            return report

        value = 41
        compile_case("initial LLVM Release", "miss")
        compile_case("unchanged LLVM Release", "hit_before_frontend")
        # Switching directory entries must preserve both executables. Exercise
        # the exact run-directory path as well as compile's explicit file path.
        with tempfile.TemporaryDirectory(prefix="silex-cache-second-entry-") as second:
            second_root = Path(second)
            (second_root / "Main.sx").write_text('func main() { print(97) }\n')
            for directory, output, expected in (
                (root, 41, "hit_before_frontend"),
                (second_root, 97, "miss"),
                (root, 41, "hit_before_frontend"),
                (second_root, 97, "hit_before_frontend"),
            ):
                result = subprocess.run([str(compiler), "run", str(directory),
                                         "--backend", "llvm", "--release"],
                                        env=env, capture_output=True, text=True, check=True)
                assert result.stdout.strip() == str(output) and not result.stderr, result
                report = json.loads(trace.read_text())
                assert report["cache_result"] == expected, report
                if expected == "hit_before_frontend":
                    for phase in ("frontend_total", "optimization", "lowering", "emission", "linking"):
                        assert next(p for p in report["phases"] if p["name"] == phase)["invocations"] == 0, report
            print("alternating run directories preserves both executables", flush=True)
        compile_case("separate Debug artifact", "miss", mode="debug")
        compile_case("unchanged LLVM Debug", "hit_before_frontend", mode="debug")
        compile_case("separate native artifact", "miss", backend="native")
        compile_case("native discovery preserves LLVM reuse", "hit_before_frontend")
        source.write_text('func main() { print(42) }\n')
        value = 42
        edited = compile_case("changed source invalidates", "miss")
        assert edited["metrics"]["llvm_units_compiled"] == 1, edited
        assert edited["metrics"]["llvm_functions_reused"] > 0, edited
        compile_case("changed source now cached", "hit_before_frontend")
        compile_case("nocache bypasses executable", "disabled", extra=("--nocache",))
        dependency = root / "Helper.sx"
        dependency.write_text('public func answer() int { return 42 }\n')
        source.write_text('use Module.Helper.answer\nfunc main() { print(answer()) }\n')
        compile_case("new dependency graph", "miss")
        compile_case("unchanged dependency graph", "hit_before_frontend")
        dependency.write_text('public func answer() int { return 43 }\n')
        value = 43
        compile_case("changed imported source invalidates", "miss")
        compile_case("changed dependency now cached", "hit_before_frontend")
        (root / "Package.json").write_text('{"sources":"."}\n')
        compile_case("new ancestor manifest invalidates", "miss")
        compile_case("unchanged manifest cached", "hit_before_frontend")
        # IR requests must not disappear behind an early executable hit.
        for _ in range(2):
            result = subprocess.run([str(compiler), "run", str(source), "--backend", "llvm",
                                     "--release", "--emit-ir"], env=env,
                                    capture_output=True, text=True, check=True)
            report = json.loads(trace.read_text())
            assert report["cache_result"] == "hit_after_frontend", report
            assert next(p for p in report["phases"] if p["name"] == "frontend_total")["invocations"] > 0, report
            assert "func @main(" in result.stdout and result.stdout.endswith("43\n"), result
        print("cached run preserves --emit-ir", flush=True)

        # Changing a package link leaves the former checkout's bytes untouched.
        # It must nevertheless invalidate an executable that used that checkout.
        with tempfile.TemporaryDirectory(prefix="silex-cache-package-") as packages:
            links = root / ".silex" / "links"
            links.mkdir(parents=True)
            for name, number in (("First", 61), ("Second", 62)):
                package = Path(packages) / name
                (package / "Module").mkdir(parents=True)
                (package / "Package.json").write_text('{"name":"CacheDependency","version":"1.0.0","requires":{"silex":">=0.44.1"}}\n')
                (package / "Module" / "Api.sx").write_text(f"public func answer() int {{ return {number} }}\n")
            link = links / "CacheDependency.json"
            link.write_text(json.dumps({"path": str(Path(packages) / "First")}))
            source.write_text('use CacheDependency.Api.answer\nfunc main() { print(answer()) }\n')
            (root / "Package.json").write_text('{"sources":".","dependencies":{"CacheDependency":"^1.0.0"}}\n')
            value = 61
            compile_case("linked package", "miss")
            compile_case("unchanged linked package", "hit_before_frontend")
            link.write_text(json.dumps({"path": str(Path(packages) / "Second")}))
            value = 62
            compile_case("relinked package invalidates", "miss")
            compile_case("relinked package now cached", "hit_before_frontend")
            compile_case("native linked package", "miss", backend="native")
            link.write_text(json.dumps({"path": str(Path(packages) / "First")}))
            value = 61
            compile_case("native relink invalidates", "miss", backend="native")
            compile_case("native relink now cached", "hit_before_frontend", backend="native")
            link.write_text(json.dumps({"path": str(Path(packages) / "Second")}))
            value = 62
            compile_case("LLVM state survives native relink", "hit_before_frontend")
            # The active paths and their bytes stay identical. Only the
            # unavailable-module set in the live package graph changes.
            inactive = Path(packages) / "Second" / "Platform" / "Other" / "Module"
            inactive.mkdir(parents=True)
            hidden = inactive / "Hidden.sx"
            hidden.write_text("public func number() int { return 7 }\n")
            report = compile_case("changed discovery with identical active files", "miss")
            assert report["metrics"]["discovery_reused"]
            hidden.unlink()
            report = compile_case("restored graph selects prior executable", "hit_after_frontend")
            assert report["metrics"]["discovery_reused"]
            extra_module = Path(packages) / "Second" / "Module" / "Extra.sx"
            extra_module.write_text("public func number() int { return 1 }\n")
            report = compile_case("added module invalidates discovery", "miss")
            assert report["metrics"]["discovery_reused"]
            compile_case("added module now cached", "hit_before_frontend")
            extra_module.write_text("public func number() int { return 2 }\n")
            report = compile_case("changed indexed source invalidates", "miss")
            assert report["metrics"]["discovery_reused"]
            metrics = report["metrics"]
            assert metrics["input_digests_reused"] == metrics["dependency_files"] > 0
            extra_module.unlink()
            compile_case("removed module restores prior executable", "hit_after_frontend")
            compile_case("restored discovery now cached", "hit_before_frontend")


if __name__ == "__main__":
    main()
