#!/usr/bin/env python3
"""Check Debug native machine reuse across edits from the workspace root."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(compiler, root):
    shared = root / "Shared.sx"
    shared.write_text(
        """public struct Point {
    let x:float
    let y:float
}
func bump(value:&int) { value += 7 }
public func answer(seed:int) int {
    var value = seed
    let snapshot = value
    bump(value)
    let point = Point(x:(value as float), y:(snapshot as float))
    if point.x > point.y { return value }
    return 0
}
"""
    )
    main = root / "Main.sx"
    trace = root / "trace.json"
    env = dict(os.environ, SILEX_COMPILATION_TRACE=str(trace), SILEX_USER_PACKAGE_ALLOWLIST="STD")

    def run(expected, cache_result, extra=()):
        command = [str(compiler), "run", str(main), *extra]
        result = subprocess.run(command, env=env, capture_output=True, text=True)
        assert result.returncode == 0, (command, result.stdout, result.stderr)
        assert result.stdout.splitlines() == [str(expected)], (command, result.stdout)
        report = json.loads(trace.read_text())
        assert report["cache_result"] == cache_result, report
        return report["metrics"]

    source = "use Module.Shared.answer\nfunc main() { print(answer(4) + 1) }\n"
    main.write_text(source)
    assert run(12, "miss")["debug_machine_functions_reused"] == 0
    main.write_text(source.replace("+ 1", "+ 2"))
    edited = run(13, "miss")
    assert 0 < edited["debug_machine_functions_reused"] < edited["machine_functions"], edited
    assert edited["debug_machine_lowering_reused"] > 0, edited
    run(13, "hit_before_frontend")
    assert run(13, "disabled", extra=("--nocache",))["debug_machine_functions_reused"] == 0
    shared.write_text(shared.read_text().replace("    let x:float\n    let y:float", "    let y:float\n    let x:float"))
    layout_edit = run(13, "miss")
    assert layout_edit["debug_machine_lowering_reused"] == 0, layout_edit
    assert layout_edit["debug_machine_functions_reused"] > 0, layout_edit
    main.write_text(source.replace("+ 1", "+ 3"))
    assert run(14, "miss")["debug_machine_functions_reused"] > 0


if __name__ == "__main__":
    executable = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="silex-debug-cache-") as directory:
        verify(executable, Path(directory).resolve())
    print("Debug native cache reuses unchanged machine functions across source edits")
