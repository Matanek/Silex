# Cache and editor tooling

The cache and editor server reuse compiler contracts without exposing AST, IR,
or target representations as public APIs.

## Reuse compilation results

Source-compiling commands root their private cache at
`<invocation-cwd>/.silex/cache`. Content-addressed, versioned entries persist
module ASTs, portable typed IR, complete native inputs with their boundary
providers, Release and machine functions that are safe to reuse
independently, and mode-specific linked executables. Exact source and
boundary-archive contents are re-hashed before reuse; corrupt or unavailable
entries are misses, and atomic publication prevents readers from observing
partial data. Native images use target-specific Mach-O, ELF or PE cache
kinds.

On an executable lookup, the previous compilation can rule out an early
hit by checking up to eight loaded project sources. Matching this sample
never authorizes reuse. All indexed files, including unimported modules,
still participate in the content key. Source digests are folded in sorted
path order, independently of worker scheduling. The running compiler is
read in four fixed ranges, including any final partial range. Its identity
is the same for every worker count. The changed private format invalidates
older generations.

With at least five available workers, cached native and LLVM builds can
resolve packages while four readers fingerprint the compiler. The CLI joins
the readers before cache maintenance and lookup. Failed speculative resolution
leaves diagnostics to the ordinary compilation path. The current graph can
prioritize reads of fragments in portable package roots. Every indexed source
still contributes its digest, including late reads and nested fragments.

When an executable lookup resolves the package graph and module index,
the frontend can reuse these live results on a miss in the same invocation.
The executable key includes a structural fingerprint of the ordered graph
and index, including unavailable modules. Changing the graph can invalidate
an executable even when all active file bytes and paths remain identical.
Each key computation reads each ancestor manifest once and folds its path
and content digest at every occurrence. The private v87 format requires
an initial rebuild. Compiler builds targeting ARM64 hosts with SHA-2
instructions use SHA-256 for file contents and observations. Other builds
use BLAKE3. The host compiler determines the algorithm for every target.

When lookup validates the graph but misses the executable, the CLI retains
the input digests from that lookup until the frontend completes. Publication
requires matching ordered paths and matching bytes for every loaded source.
A conflicting read prevents publication. Additional resources or a different
file list require a fresh key. Manifests and boundary providers still enter
the key computed after analysis.

After a sampled edit, readers prioritize module fragments while the frontend
resolves the current graph. A 2 MiB buffer shared across the readers can
retain complete fragments smaller than 64 KiB. Catalog discovery may borrow
a ready fragment when the full ordered module paths match. Otherwise the
frontend reads the file normally. The compiler joins the readers on every
exit and compares observed sources with the corresponding file digests.
An incomplete scan after borrowing a fragment or conflicting bytes prevents
publishing entry IR, backend state and the executable. Additional resources
require a fresh key covering every input. Manifest and boundary checks
continue to use current build inputs.

The CLI can serialize the backend state and portable IR while readers are
running. It waits for verification before publishing any of these entries.
An existing frontend dependency list is refreshed in place only if its cache
header and entire payload match. A missing, different or corrupt list is
replaced atomically. Executable publication still copies the output file.

The semantic package cache fingerprints the composed and specialized AST.
Ordinary project function bodies that cannot be evaluated at compile time
are analyzed again and omitted from this key. Declaration signatures, field
layouts, defaults, protocol implementations and generated specializations
remain part of the fingerprint. Cached source locations in an edited project
file force the affected function to be lowered again.

Cached generated bodies carry their shader sources, includes and embedded
file uses. The analyzer checks these files before reusing the bodies and
restores their paths and owners when it skips the intrinsics that read them.
Source functions discover their own dependencies again, so removing an embed
from a project function also removes that dependency from the next build.
Named package functions can also reuse lowered IR when their analysis has no
state to replay, such as asset dependencies, tuple inference, or discovery
of callback captures and bound methods.

With multiple compilation workers, HLSL compilation overlaps semantic lowering
and independent shader stages can run concurrently. Shadercross compiles
each stage to SPIR-V once. Reflection and the requested target formats then
share that intermediate. The frontend fills the shader operands and consumes
diagnostics in request order before publishing typed functions. A single
worker resolves each program synchronously. The intermediate and other
Shadercross outputs are isolated per build and removed after reading.
Shader sources and includes continue to participate in cache invalidation.

In a compilation trace, `shader_compilation` measures time spent running
shader batches. `shader_wait` measures the remaining wait after semantic
lowering. The batch time can overlap other frontend phases.

Native Debug builds keep one snapshot of prepared machine functions per
entry and target. The lookup runs before instruction lowering. It checks the
prepared portable IR, including source positions, and each function's string
indices in the current program. Type layouts, ownership facts and external
signatures are checked as shared context. Matching functions skip instruction
lowering, stack-copy cleanup and register placement. The current program
supplies the string table and other data for emission. A function that needs
lowering can still skip cleanup and register placement when its lowered
instructions and the external ABI match. Both lookups refer to a single copy
of the prepared function in the same checksummed, bounded snapshot.

`-n` and `--nocache` bypass reusable compilation entries. `run` still writes
its private executable under `.silex/run/`; the option forces rebuilding it
and does not change the command's output location.

## Bound retained local history

The local cache shares a 320 MiB history allowance across typed/native entries,
artifacts, shader trees, run/test executables and LLVM staging trees. Its effective
limit is the larger of that allowance and the current compilation's working set.
The oldest unused entries are removed first; entries written or read by the
current compilation are protected. A later smaller compilation releases the old
peak. This bounds retained history without making an oversized active program
rebuild on every invocation. It is a logical-size policy, not an exact bound on
filesystem allocation or installed package/toolchain archives.

Native cache misses and interpreter invocations enforce this policy on function
exit, after all publications, including failure exits. Native executable hits
before the frontend do not run this post-mutation scan. `--nocache` bypasses the
reusable entries and their maintenance; it does not remove existing entries.

Run `python3 Silex/Toolchain/Tools/VerifyCacheRetention.py <built-cli>` from the
workspace root, without concurrent builds, to verify final native/interpreter
publication, an interpreter error exit, and a native executable hit. It uses the shared cache,
temporary sources and an oldest sparse history file. It checks native Debug/Release
A/B reuse and imported-source invalidation using small console programs, then
removes its private probe files even on failure. The retention probe does not
launch its native executable.

## Share LLVM compilation fragments

On the supported macOS ARM64 LLVM backend, a new application or an edited entry
can reuse unchanged machine code from `~/.silex/cache/compiled-v1`. The store is
shared by invocation directories, and is separate from the local executable
and semantic caches. Package composition still uses typed Silex declarations;
these private objects do not constitute a package ABI.

After Silex optimization, the LLVM splitter assigns functions stable identities
from their source provenance, qualified name, and typed signature. Type names,
class/protocol tags, globals, and literals no longer depend on the consumer's
numeric tables. Each key includes compiler identity, private schema, LLVM
version, target, CPU, mode, and the complete canonical unit text. Referenced
layouts and declarations are part of that text. Conflicting identities are
rejected instead of choosing an arbitrary definition.

Release units include `available_externally` bodies for direct callees, with at
most two call edges, 48 KiB per imported body, and 192 KiB of imports per unit.
This permits LLVM inlining while keeping cache invalidation explicit: changing
an imported body invalidates its caller's unit. Address references alone do not
import a body. Debug does not import bodies. LLVM optimization remains local to
each unit, so performance can differ from the former whole-program pipeline.
Uncached units compile using at most four workers; cached objects are copied to
private staging before linkage. Raw/optimized LLVM text and staging objects are
removed when the build completes, including failures.

The same store retains the interval solver's decisions for large numeric control
flow graphs (at least 16 blocks and 64 value slots). Its key preserves numeric
operations, integer widths, value identities, and control flow, while removing
unrelated consumer symbol indices. Only proved check removals and comparison
folds are cached; they are applied to the current instructions, retaining their
current symbol references and diagnostic locations. Other Silex optimization
passes and frontend composition still run after an entry changes.

The shared store retains at most **512 MiB of accounted storage and 8,192
records**, across applications, targets, modes, and compiler versions. Accounting
rounds each record to 4 KiB blocks and adds 4 KiB for metadata. Publication evicts
least-recently-used records to admit new ones; individual oversized records are
not retained. Filesystem overhead can vary, so this is an accounting bound,
not a portable guarantee of exact allocated disk bytes. The existing local
320 MiB history policy and installed package/toolchain archives are separate.

Readers validate a content checksum and own private bytes, so concurrent
eviction cannot break an active link. Writers hold a shared interprocess lock,
prune once per publication batch, and atomically rename complete records. An
interrupted pending record is removed on the next publication. Cache corruption
or unavailable storage causes a miss. `--nocache` bypasses this store as well.

Tests in `Sources/Llvm/Units.zig` cover consumer renumbering, layout/body
invalidation, imported callees, and literal preservation. `Sources/Llvm/Store.zig`
covers checksum failures, byte/entry limits, replacement, and concurrent writers.
The range solver tests compare relocated cached decisions with fresh analysis.

## Serve editors

The command `silex lsp` speaks framed JSON-RPC over standard input and
output. Its public capabilities describe editor intentions; AST and IR
structures remain private implementation details.
