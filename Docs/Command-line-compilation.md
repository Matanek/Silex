# Command-line compilation

The source-compiling commands select an execution or output intention without
changing Silex semantics.

## Run, interpret, and compile

The command `silex run [source.sx|directory] [--backend native|llvm]
[-d|--debug|-r|--release] [-n|--nocache]` expresses the intent to execute on
the host. An explicit source remains authoritative. A directory selects its
only direct `.sx` source that declares a root `main`; omitting the operand uses
the current directory. Discovery is non-recursive and gives no preference to
`Main.sx`. Zero candidates and multiple candidates are deterministic errors,
with the ambiguous paths listed so the user can select one explicitly.

Directory discovery resolves to one physical source before project discovery,
cache lookup or compilation. Every later stage therefore retains the existing
explicit-entry contract, including artifact identity, diagnostics, asset
provenance and the source directory used as the child process's working
directory.

`run` emits a private executable under `.silex/run/`, inherits the
terminal streams, waits for the program and returns its exit code. Debug is
the `run` default; `--release` applies shared semantics-preserving optimization
before backend lowering. `compile` continues to default to Release. Native
Debug applies bounded local value preparation, straight-line helper inlining,
stack-copy cleanup and target-specific register placement. It retains
checks and source metadata; small helpers may no longer form separate debugger
frames. Release continues through deeper control-flow and global optimization.
Raw machine lowering remains available to compiler tests for backend diagnosis.
See [Debug preparation and its qualification](Debug-preparation.md) and the
[earlier stack-copy qualification](Debug-copy-cleanup.md).
When a native child terminates through a
signal, the CLI reports its
symbolic name and meaning, source, mode, retained executable, no-cache Debug
reproduction and host debugger command. It identifies native fault owners as
generated code, embedded runtime or package boundary candidates without
selecting one before diagnosis. On `macos-arm64`, every Debug image also
exports address-ordered source symbols carrying the Silex function, physical
`.sx` path, line and column; LLDB therefore resolves native crash frames back
to source even though Release keeps those symbols out of the performance
image.

`silex interpret <source.sx> [-n|--nocache] [--emit-ir]` explicitly selects
the reference interpreter. It is intended for semantic validation and cannot
execute most platform boundaries. It rejects `--backend` because interpretation
is not a compilation backend. `silex compile <source.sx>
[--backend native|llvm] [--target <target>] [-d|--debug|-r|--release] [-n|--nocache]
-o|--output <executable>` emits at a caller-selected path without running it.

`silex test <source.sx|directory> [--backend native|llvm]` compiles each test
entry with the selected backend. An omitted backend selects `native` on every
supported host. An explicit selection never falls back to the other backend:
unsupported targets, missing tools, or unsupported IR fail with the selected
backend named in the diagnostic.

The explicit LLVM backend is currently bounded to a `macos-arm64` host running
macOS 14 or later and requires LLVM 21.1.8. `silex setup` installs the verified
toolchain under the user toolchain root; the CLI verifies `opt`, `llc`, their LLVM version
and reported host CPU before compilation. `SILEX_LLVM_DIR` may override that
managed installation for compiler development. Building `silex` and using
`--backend native` do not load or execute LLVM.

On macOS, package-provider linkage first uses the selected Apple developer
tools when both the SDK and compiler runtime are usable. If that selection is
unavailable, including when Xcode's license blocks its tools, the linker tries
installed Command Line Tools instead. It applies the same private choice to
SDK discovery, runtime discovery and the linker child for both `native` and
`llvm`; callers do not need to set `DEVELOPER_DIR`.

## Keep one bounded cache per execution context

Source-compiling commands use `.silex` below the directory from which `silex`
is invoked. The source path does not select another cache root. Running
examples, packages, and consumers from one workspace root therefore shares one
cache without creating `.silex` directories beside each source.

The compiler keeps a 320 MiB rolling reserve for historical entries across
frontend fragments, native artifacts, generated shaders, tests, and run
outputs. This reserve controls retention, not whether useful current work may
be cached. If the current cacheable working set is larger, Silex evicts older
history and admits the complete current set; the effective bound becomes that
working-set size. A later smaller session recovers the old peak rather than
retaining it as a permanent floor.

Cache entries belong to one compiler identity and private format generation.
Executable identities also include the selected backend, compiler version,
target, mode, and backend tool configuration. Native and LLVM outputs therefore
cannot satisfy one another's cache lookups. The `run` filename exposes the
backend identity for inspection.
Changing either clears the previous generated generation. Writes are atomic,
and a missing, truncated, corrupt, or unknown entry becomes a miss. A storage
failure may prevent publication but does not invalidate a successful
compilation. `--nocache` performs no reusable cache reads or writes.

LLVM and native compilation both revalidate the saved source and provider list
before parsing or semantic analysis. They also resolve the current package
graph and compare its identity and module inventory. Changes to package links, installed package
selection, or module membership cannot reuse a stale executable. The executable
key covers all indexed sources, including those used through cached semantic
fragments, and embedded assets. This validation discovers modules without
parsing or analyzing them. An unchanged executable skips analysis, Release
optimization, emission, and linkage. LLVM `--emit-ir` still runs the frontend
and optimizer to produce the requested IR. The executable-cache regression is
`python3 Silex/Toolchain/Tools/VerifyCliCache.py Silex/Toolchain/zig-out/bin/silex`,
run from the workspace root on macOS ARM64 with managed LLVM installed.

An unchanged package graph may publish one private binary semantic fragment in
this same root cache. It contains generated functions only when their package,
source declaration, and referenced function identities can be mapped without
ambiguity. Project-owned extensions, entry-dependent specializations, bound
methods, source-function side effects, and uncertain references are rebuilt.
The fragment is replaced by the current package working set rather than merged
with every entry ever compiled. Its key covers package sources and ancestor
manifests, target, test mode, private format, and compiler identity; it is not a
package ABI or a public precompiled-interface format.

LLVM additionally shares compiled functions between consumers through the
user-global `~/.silex/cache/compiled-v1` store. Typed composition and Silex
optimization still precede this lookup; unchanged canonical LLVM functions
reuse their machine code even when a different application consumes them.
Release imports a bounded set of callee bodies for LLVM inlining, and those
bodies participate in the caller's key. A changed caller does not invalidate
an unchanged callee. See [shared compilation fragments](Cache-and-editor-tooling.md#share-llvm-compilation-fragments)
for identity, invalidation, and storage limits.

## Report interactive progress

In an interactive terminal, compilation and package installation show a live
activity indicator and elapsed seconds. Compilation distinguishes source
analysis, Silex optimization, backend optimization, machine code generation,
linkage, and output publication. Installation reports its current package and
the number of completed packages; unknown totals have no percentage.

`CliProgress` uses the terminal renderer from `std.Progress`, with a cancellable
activity worker that continues updating during CPU work and blocking child
processes. Labels are copied before returning to callers. Deferred cleanup
joins the worker on success and failure, and stops the renderer before the
application starts. Diagnostics and completed-package messages use the shared
stderr lock so subsequent redraws preserve them. IR writes to stdout also hold
that lock when sharing the terminal.

Progress starts after a short delay to avoid flashing on cache hits. Redirected
stderr remains quiet; `TERM=dumb` uses static stage messages. The renderer clips
to terminal width and clears transient activity when the operation ends.
`zig build test-cli-progress` uses Python 3 and POSIX pseudo-terminals to verify
animation, elapsed time, narrow terminals, diagnostic preservation, package
counts, cleanup before application output, and redirected stderr.

## Trace compiler phases for benchmarks

Compiler benchmarks can set the private `SILEX_COMPILATION_TRACE` environment
variable to an output JSON path. `run` and `compile` then write one structured
report for their compilation stage. Normal invocations do not allocate a
trace payload, create a report, or print a phase timing report.

The report identifies the command, selected backend, source, target, mode, compiler version,
selected compiler worker count, cache result, success state, total elapsed
time, phase durations, and structural metrics. Native compilation selects one
worker below 256 reachable functions. Larger programs use up to four workers,
bounded by the host CPU count, for independent Release optimization and ARM64
function lowering. Compiler identity and large executable input sets can
use up to four readers even for a small reachable program. Cache input sets
below 256 files use one reader. With four workers, speculative cache reads
reserve two workers for the frontend. On hosts with spare cores, the combined
budget for speculative reads and discovery can reach six, split three and
three. The function passes keep their separate four-worker limit. Module discovery can scan independent
roots in parallel from eight roots onward. Catalog reads can run in parallel
from sixteen unread eligible files onward. The compiler consumes both sets of results
in graph or provider order, including errors. Parsing and merging remain
sequential. The trace worker count describes function passes.
The trace metric `discovery_reused` indicates that a cache lookup supplied
the current graph to the frontend. `catalog_reads_reused` counts complete
fragment reads shared with catalog discovery in this invocation.
`input_digests_reused` counts file digests accepted after frontend checks
from read-ahead or an unsuccessful executable lookup in this invocation.
Global transformations, cache publication, emission and linking remain
sequential barriers. The private
`SILEX_COMPILATION_WORKERS` benchmark variable can request a count, still
bounded to this policy. It is not a supported command-line setting or a public
configuration contract.

On cached builds with at least five available workers, package resolution
can overlap compiler fingerprinting at startup. When it succeeds the trace
includes that interval in total time and records package resolution separately
from the frontend and cache validation spans. Avoid summing nested spans.

Frontend subphases otherwise cover package resolution, module discovery and loading,
composition, specialization, interface construction, and semantic analysis.
Semantic measurements further separate materialization, preparation,
validation, source functions, generated constructors and methods, resource
helpers, finalization, and the complete callback-provenance check. Callback
metrics count origins not discharged by the immediate-use proof, created frames,
evaluations, frame-lookup visits, mutable-fact invalidation requests, and cells
actually scanned by those requests. These counters are collected only for an
enabled trace and do not change the ownership proof. Backend phases cover cache validation, program
closure, shared optimization, backend lowering, emission, linking, output, and
cache publication; native register allocation remains separately measured. The
structural metrics report both the complete portable function count and the
reachable portable function count presented to the selected backend. Cache
metrics separately report entry hits, misses,
relocation failures, bytes read, and bytes written so a fast result can be
distinguished from an expensive cache representation.

`frontend_total` contains its frontend subphases, so phase values are not all
additive. Every duration uses a monotonic clock. The compiler report deliberately
does not claim process CPU or peak RSS; the owning benchmark records those from
the process boundary and preserves every raw sample. The JSON schema is private
toolchain data and may evolve with the compiler rather than becoming a public
CLI or IR contract.

LLVM trace metrics include `llvm_units_reused`, `llvm_units_compiled`,
`llvm_functions_reused`, `range_functions_reused`, and
`range_functions_computed`. A unit normally owns one Silex function and its
optional C boundary callback; runtime helpers, mutable globals, and the process
entry have separate units. Cache hits require no LLVM subprocess. Misses run
through bounded workers, with completed-unit progress in interactive terminals.

## LLVM test-runner allocation lifetime

The LLVM test command composes each source file once, then closes and emits
one executable per test. A per-test arena owns that case's scoped IR, LLVM
text, object staging and process output. It is released after success, failure
or a rejected case; the shared composition remains alive for the file.

`Tools/VerifyLlvmTestMemory.py` exercises one and 64 tests of the same generated
helper on macOS ARM64, without packages or native providers. It checks all
results and bounds peak-memory growth to three times the single-test peak;
it makes no timing claim. Run it from the workspace or Spec group root with
`--compiler Silex/Toolchain/zig-out/bin/silex --report <report.json>`.
