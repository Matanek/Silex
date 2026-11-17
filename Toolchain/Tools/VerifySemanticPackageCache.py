#!/usr/bin/env python3
"""Verify package IR reuse across edits from the workspace root."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(compiler, root):
    dependency = root / "Dependency"
    (dependency / "Module").mkdir(parents=True)
    (dependency / "Package.json").write_text(json.dumps({
        "name": "SemanticCacheFixture",
        "version": "1.0.0",
        "requires": {"silex": ">=0.48.0"},
    }))
    package_source = dependency / "Module" / "Api.sx"
    package_body = """public struct Reader {
    func message() str { return embed_text("package.txt") }
}
public struct Box<T> {
    let value:T
    func get() T { return self.value }
}
"""
    package_source.write_text(package_body)
    package_asset = package_source.with_name("package.txt")
    package_asset.write_text("package")
    app = root / "App"
    links = app / ".silex" / "links"
    links.mkdir(parents=True)
    (links / "SemanticCacheFixture.json").write_text(json.dumps({"path": str(dependency)}))
    (app / "Package.json").write_text(json.dumps({
        "sources": ".",
        "dependencies": {"SemanticCacheFixture": "^1.0.0"},
    }))
    app_asset = app / "app.txt"
    app_asset.write_text("app asset")
    source = app / "Main.sx"
    app_body = """use SemanticCacheFixture.Api
struct Sample { let value:int = 41 }
func main() {
    print(Api.Reader().message())
    let box = Api.Box<Sample>(value:Sample())
    print(box.get().value)
    print(embed_text("app.txt"))
}
func later() { print("second function") }
"""
    trace = root / "trace.json"
    env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace), SILEX_USER_PACKAGE_ALLOWLIST="STD")

    def run(label, expected, cache, reuse=None, extra=()):
        command = [str(compiler), "run", str(source), *extra]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        assert result.returncode == 0, (label, result.stdout, result.stderr)
        assert result.stdout.splitlines() == expected, (label, result.stdout)
        report = json.loads(trace.read_text())
        assert report["cache_result"] == cache, (label, report["cache_result"])
        hits = report["metrics"]["package_functions_reused"]
        if reuse is not None:
            assert (hits > 0) == reuse, (label, hits)

    source.write_text(app_body)
    run("initial compilation", ["package", "41", "app asset"], "miss", reuse=False)
    source.write_text(app_body.replace('print(embed_text("app.txt"))', 'print("edited runtime body without an asset")'))
    run("runtime-only edit", ["package", "41", "edited runtime body without an asset"], "miss", reuse=True)
    app_asset.unlink()
    run("unused asset removed", ["package", "41", "edited runtime body without an asset"], "hit_before_frontend")

    edited = source.read_text().replace("let value:int = 41", "let pad:int = 7; let value:int = 42")
    source.write_text(edited)
    run("generic argument layout and default changed", ["package", "42", "edited runtime body without an asset"], "miss", reuse=False)
    run("generic edit agrees with uncached lowering", ["package", "42", "edited runtime body without an asset"], "disabled", extra=("--nocache",))

    package_asset.write_text("new package asset")
    run("package asset changed", ["new package asset", "42", "edited runtime body without an asset"], "miss", reuse=False)
    package_source.write_text(package_body.replace('embed_text("package.txt")', '"new dependency body"'))
    run("package source changed", ["new dependency body", "42", "edited runtime body without an asset"], "miss", reuse=False)

    interpretation = subprocess.run(
        [str(compiler), "interpret", str(source), "--nocache"],
        env=env, capture_output=True, text=True, check=True,
    )
    assert interpretation.stdout.splitlines() == ["new dependency body", "42", "edited runtime body without an asset"], interpretation.stdout

    # This dependency only has source functions. Its plain function can be
    # reused while the function that reads a file rediscovers its dependency.
    package_source.write_text(
        'public func number() int { return 73 }\n'
        'public func asset() str { return embed_text("package.txt") }\n'
        'public func tuple_number() int { let (first, second) = (4, 5); return first + second }\n'
    )
    standalone = """use SemanticCacheFixture.Api
func main() {
    print(Api.number())
    print(Api.asset())
    print(Api.tuple_number())
    print("first body")
}
"""
    source.write_text(standalone)
    run("named package functions", ["73", "new package asset", "9", "first body"], "miss", reuse=False)
    source.write_text(standalone.replace("first body", "edited body"))
    run("named package function reused", ["73", "new package asset", "9", "edited body"], "miss", reuse=True)
    package_asset.write_text("asset read again")
    run("named package function rereads its asset", ["73", "asset read again", "9", "edited body"], "miss", reuse=True)


if __name__ == "__main__":
    executable = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="silex-semantic-cache-") as directory:
        verify(executable, Path(directory).resolve())
    print("semantic package cache reuses runtime edits and invalidates changed inputs")
