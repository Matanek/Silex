# Native code generation

Native lowering begins only after composition has produced portable typed IR.
Each backend owns its machine convention, executable format, system boundary,
and target-specific proof.

## Close the native program

Native compilation computes one transitive function closure before Release
optimization or Debug lowering. An executable starts from its semantic `main`
entry; a native test compilation starts from all selected test entries. Static
initialization is already attached to those entries as typed calls.

The closure follows direct calls, function references, every declared dynamic
dispatch implementation, and class finalizers. An indirect call therefore
retains the callback declarations whose function references can reach it. When
semantic dispatch exposes several valid implementations, the closure keeps
all of them rather than selecting a target speculatively.

Retained functions preserve their original order. Their numeric identities and
all embedded call, callback, dispatch, and finalizer identities are remapped as
one deterministic operation. ARM64 and X64 consequently receive the same
closed portable program; a backend cannot independently discard a different
semantic slice. The complete typed IR remains available to diagnostics, the
reference interpreter, and `--emit-ir`.

The shared lowering resolves a fixed array's `collection_count` to its static
element count. Optimizations may introduce this IR operation while normalizing
negative indices, even when source-level `count()` calls already folded to
constants. Dynamic lists and views retain their runtime count access; a fixed
array's inline elements must never be interpreted as a list header.

## Preserve floating-point rounding

Separate floating-point operations in typed and machine IR retain their
intermediate rounding in native code. ARM64 emits a multiplication followed by
addition or subtraction as separate instructions, even when the product has a
single use. An implicit fused multiply-add changes exact comparisons and is not
a valid peephole transformation without a distinct semantic permission in the IR.
The native regression corpus covers cancellation-sensitive float32/float64
expressions; encoder tests cover stack and register operands on all ARM64 formats.

Scalar and aggregate-field copies can cross general-purpose and floating-point
register banks. ARM64 transfers their payload bits with FMOV in either direction;
a register-resident leaf has no current stack home to reload. The forced-bank
regression preserves float32/float64 payloads, signed zeros and NaN payload bits.

ARM64 scalar `sqrt` and `copysign` intrinsics consume the selected lane when a
float32 operand lives in a packed register. Results update only their allocated
lane; a scalar register write must not clear the neighbouring live component.
This emission is shared by the macOS, Linux and Windows ARM64 formats. The
forced-lane machine test checks both lanes and neighbouring values, with native
execution on the macOS ARM64 host and structural emission checks for all three
system routes.

## Reuse ARM64 SIMD operands

In Release, ARM64 can keep a copied pair of float32 values in its source
register when one packed operation consumes both copies in lane order.
The encoder delays arithmetic until the second lane. The allocator checks
the entire interval through that instruction for other writes to the physical
register and for alternate control-flow entries. It assigns scalar registers
afterwards so that they respect the shared lifetime.

On 2026-12-28, the two register moves before the packed subtraction in
Boids2D disappeared. On an Apple M3 Pro running macOS 26.6.2, this raised
mean throughput by 18.3% in a paired comparison. Linux and Windows ARM64
share this allocator and passed cross-compilation of the native portability
fixture. The timing applies only to this Mac and workload.

| Native Release | Mean FPS | Population standard deviation | Measured FPS in run order |
| --- | ---: | ---: | --- |
| A, Silex `66cb683` | 79.650 | 0.367 | 79.298, 80.438, 79.634, 79.506, 79.466, 79.558 |
| B, same revision with SIMD operand reuse | 94.219 | 0.597 | 94.514, 95.086, 94.754, 93.841, 93.552, 93.565 |

To reproduce, build each compiler with Zig 0.16.0 in ReleaseFast mode.
From the workspace root, use each compiler to compile
`Silex-Benchmarks/Sources/Boids2D/Silex.sx` at benchmark revision `78d4fea`
with `--backend native --release`. Run each executable once to warm up,
then run `ABBA BAAB ABBA` with the defaults of 4,000 boids and 480 frames.
All 14 runs reported identical initial and step-four state witnesses and
immediate presentation at 1920 × 1280 pixels.

## Recognize targets

Package composition recognizes `macos-arm64`, `macos-x64`, `linux-arm64`,
`linux-x64`, `windows-arm64`, and `windows-x64`. It combines common modules
with an OS-level `Platform/<OS>/Module/` root and an optional exact
`Target/<target>/Module/` root. Recognizing and analyzing a target does not
claim that its native backend is implemented.

| Target | Machine backend | Native status |
| --- | --- | --- |
| `macos-arm64` | ARM64 | verified and distributed |
| `macos-x64` | X64 | verified and distributed by the native Intel release job |
| `linux-arm64` | ARM64 | verified and distributed by the native ARM64 release job |
| `linux-x64` | X64 | verified and distributed |
| `windows-arm64` | ARM64 | verified and distributed by the native Windows ARM64 release job |
| `windows-x64` | X64 | verified and distributed |

The target model records machine, system ABI, object, executable, runtime, and
boundary-linking capabilities separately. Sharing an ARM64 or X64 instruction
encoder therefore never makes another OS/architecture pair executable by
implication. `silex targets` lists recognized composition targets; native
commands still reject a target whose executable capability is incomplete.

## Allocation scope and remaining qualification

The allocation audit below describes native Silex 0.47.0
(`65cce7f30a9f727b08706b57fc08d91cd4bbd313`). It concerns generated programs,
not the Zig allocator used by the compiler process. The source contract stays
common; the mechanism and performance evidence do not.

| Target | Dynamic allocation mechanism | Small-allocation heap change in 0.47.0 |
| --- | --- | --- |
| `macos-arm64` | libSystem `calloc` / `free` | implemented; bounded local CCD diagnostic |
| `macos-x64` | Darwin `mmap` / `munmap` | not implemented; benefit not measured |
| `linux-arm64` | Linux `mmap` / `munmap` | not implemented; benefit not measured |
| `linux-x64` | Linux `mmap` / `munmap` | not implemented; benefit not measured |
| `windows-arm64` | `VirtualAlloc` / `VirtualFree` | not implemented; benefit not measured |
| `windows-x64` | `VirtualAlloc` / `VirtualFree` | not implemented; benefit not measured |

The owning paths are [ARM64 allocation](../Toolchain/Sources/Arm64/Allocation.zig),
its [system heap adapters](../Toolchain/Sources/Arm64/SystemHeap.zig), and
[X64 emission](../Toolchain/Sources/X64/Encoder.zig) (`emitAllocation`,
`emitRuntimeAllocateCallback`, and `emitRuntimeReleaseCallback`). At that tag,
the other five paths request virtual-memory regions for dynamic allocations. The
same kind of cost is therefore a relevant hypothesis there, not an established
speedup and not a justified non-applicable case.

The Windows implementation prepared for 0.47.1 routes both architectures through UCRT
`calloc`/`free`. ARM64 shares its preserving adapters with Darwin; X64 uses
[Windows system heap adapters](../Toolchain/Sources/X64/SystemHeap.zig) that
preserve scratch GPRs and all 128-bit SSE lanes around the platform call.
Classes, strings, collections, deep-copy and cycle callbacks use the same
allocation/free pair. This is not part of the pinned 0.47.0 table: native
Windows qualification and paired measurements are recorded in the
[allocation diagnostic](../Toolchain/Benchmarks/Native/Allocation/README.md).
The complete distribution gate still owns final publication. Linux and
macOS X64 still use their existing mapping paths.

The next allocator slice must compare equivalent fixed work against a pinned
baseline on each affected target, preserving zero initialization, alignment,
allocation-failure behavior, ownership headers, copy/cycle callbacks, and ABI
register preservation. Select the appropriate system adapter or shared policy
from that evidence; do not assume that importing Darwin's mechanism is portable.
Keep semantic regression tests separate from timings and resource measurements.

[HeapAllocation.sx](../Tests/Native/HeapAllocation.sx) checks repeated string and
collection allocations and detached snapshots. The release scripts now invoke
[QualifyHeap.mjs](../Toolchain/Tools/QualifyHeap.mjs) on every native target in
addition to [DistributionSmoke.sx](../Tests/Native/DistributionSmoke.sx). The
allocation gate executes the fixture's test, the shared native portability
tests (including class, deep-copy and cycle paths), and the fixed-work entry
point in Debug and Release. Its twelve Release samples retain the observable
checksum, compiler/executable/source hashes and host identity in a JSON report.
Timing does not decide correctness or claim parity.

From the common workspace root, a paired diagnostic accepts an optional pinned
baseline compiler as its final argument:

```sh
node Silex/Toolchain/Tools/QualifyHeap.mjs \
  Silex/Toolchain/zig-out/bin/silex /private/tmp/heap-candidate macos-arm64 \
  /absolute/path/to/pinned-baseline/silex
```

Both compilers execute the same current fixture, without compilation during
sampling, in alternating order. Compare only the same target and host; process
startup is included and min/median/max are descriptive, not a statistical
non-regression proof. The manual `heap-qualification.yml` workflow records the
same proof for an immutable published compiler on any of the six native hosts.
With `candidate=true`, it first cross-builds the exact workflow commit, then
executes that candidate and the pinned public baseline on the selected native
host. Cross-building is not the execution proof: both correctness and timing
come from the subsequent native job.
Neither wiring the gate nor recording the 0.47.0 baseline implements a heap
adapter. The subsequent Windows proofs close only the Windows slice; the two
Linux paths and macOS X64 remain untreated.

This limitation does not narrow unrelated shared transformations. For example,
[aggregate-load optimization](../Toolchain/Sources/Optimize/AggregateLoads.zig)
runs in the shared Release pipeline before target code generation; its scope
is not determined by the host used to measure it.

## Emit macOS ARM64 programs

The macOS ARM64 backend uses an internal register-and-stack ABI and reports
checked arithmetic failures through an internal status register. Ordinary
functions give every IR value a deterministic stack home. When that cumulative
layout would exceed the machine slot namespace, CFG-wide liveness lets values
whose lifetimes do not overlap reuse physical homes; address-derived storage,
locals, closure environments, and the hidden aggregate return destination stay
pinned. A recycled function remains stack-resident so register allocation never
confuses a physical home with one virtual value identity.
The first eight scalar arguments use target registers and additional scalar
or aggregate arguments use aligned outgoing stack slots; source arity is not
capped by the register count.

Native structure lowering flattens fundamental leaves into private stack-slot
spans. Aggregate arguments use internal addresses and aggregate returns use
an internal hidden destination; neither convention, nor the flattened layout,
is observable or stable outside the backend.

For programs retaining at least 256 functions, ARM64 lowering divides the
function sequence into at most four fixed ranges. Each worker writes only its
own destination range, so the final machine program keeps the canonical
function order. String collection and machine-function cache reads happen
before this parallel region; cache publication and whole-program validation
happen after it. Those barriers keep shared cache mutation and global table
construction deterministic. Smaller programs use the direct path to avoid
thread startup overhead.

Without a package-native provider, Release writes the Mach-O headers, load
commands, `__text`, entry wrapper, and ad-hoc SHA-256 code signature itself.
Debug emits the same machine code through the relocatable-object path so the
bootstrap linker can preserve its Silex source symbols. Neither path invokes
an assembler or `codesign`. A process entry executes exactly once in its own
address space, so it does not allocate the snapshot lock used to serialize
repeated in-memory runner invocations. Programs without mutable globals can
therefore omit the writable data segment entirely.

Dynamic storage on macOS ARM64 uses libSystem `calloc` and `free`, including
strings, collections, classes, and the allocation callbacks passed to the
embedded copy and cycle runtimes. Zero initialization and the existing ownership
headers are preserved. Two private adapters preserve the generated code's
scratch registers, Silex status register (`x8`), and full SIMD values across the C calls;
the platform-reserved `x18` is left untouched. This avoids mapping and unmapping
a virtual-memory region for each small allocation.

These runtime imports belong to the encoded image, not portable IR. Both the
direct Mach-O writer and the relocatable-object writer include them, and the
in-memory native test runner resolves the same allocator. Images without
allocation retain their original imports. Windows reuses the preserving ARM64
adapter with its own imports; Linux and macOS X64 retain mapping-based allocation.

## Emit macOS X64 programs

The macOS X64 backend shares the X64 instruction encoder with Linux and
Windows while selecting a Darwin runtime and the System V register and stack
rules required by the Apple C ABI. Internal Silex calls remain private to the
backend; named and indirect package boundaries are lowered separately to C
calls, including integer and floating-point arguments beyond the available
registers.

Release programs without a native package boundary are written directly as
x86_64 Mach-O executables with `LC_MAIN`, a macOS 13 minimum version, separate
text and data segments, and an ad-hoc SHA-256 code signature. Debug programs
and builds that reference a package archive use x86_64 Mach-O objects,
PC-relative data and branch relocations, and the bootstrap Zig linker. The
embedded float formatting, deep-copy, and cycle-collection helpers are built
as x86_64 Mach-O runtime inputs rather than reusing their ELF images.

The `macos-15-intel` native-portability job builds the compiler with the
official x86_64 Zig archive, installs the private linker and universal
Shadercross asset into a clean home, verifies the asset's x86_64 slice, and
executes `setup`, `compile`, `run`, `test`, direct emission, linked emission,
and a package boundary on an Intel host. Rosetta executions are useful local
diagnostics but are not the target's native verification gate.

## Adapt native callbacks and indirect C calls

`C.function_address` adds a distinct `c_abi` function reference to typed IR.
An ordinary Silex function value retains its internal entry convention. Every
IR rewrite, including reachable-program closure and operand rewriting, must
preserve this distinction. Losing it can leave integer callbacks apparently
working while floating arguments use the wrong register bank.

The shared C ABI planner classifies scalar arguments and flat records of
64-bit numeric leaves. ARM64 recognizes homogeneous floating aggregates of up
to four doubles; Windows X64 passes multi-field records indirectly; SysV X64
classifies small records into general and SSE lanes. Register exhaustion keeps
an aggregate whole. Named scalar boundaries and `C.call` use the same argument
planner. Results remain scalar.

A C callback snapshots all native arguments before assigning internal argument
registers. ARM64 preserves d8–d15, and Windows X64 preserves XMM6–XMM15 in
addition to general nonvolatile registers. Outgoing native stack storage must
not change the base used to read existing Silex homes: the ARM64 call emitter
retains the original SP while building native arguments and record copies.

[CallbackAbiTests](../Toolchain/Sources/CallbackAbiTests.zig) compares emitted
entries and indirect calls to independent native callers and callees, after
closing the reachable graph and with Debug/Release Silex lowering.
[CallbackScalarABI](../Tests/Native/CallbackScalarABI.sx) also traverses the CLI
pipeline. A matching pair of adapters alone cannot establish an external ABI.
Executing a compatible foreign ABI fragment on the development host does not
execute that operating system or qualify its provider.

## Link native package boundaries

For a referenced package-private provider, the compiler writes a relocatable
object for the selected target: ARM64 or X64 Mach-O, x64 or AArch64 ELF, or
x64/ARM64 COFF. On macOS, the managed Zig linker runs without its automatic
standard libraries; Silex supplies `libSystem` and Apple's granular target
runtime explicitly. Platform availability helpers are therefore resolved
without pulling Zig's monolithic compiler-rt math implementations. Windows
ARM64 retains COFF and links directly to UCRT with a compiler-owned startup
object. That entry initializes narrow/wide arguments and environments, runs
native initializers, provides the PE TLS directory, and exits through UCRT to
run finalizers and flush streams. The temporary startup object is deleted after
linking and adds no persistent cache. Before publishing the executable, a small
private PE section identifies the linker's GNU constructor, destructor and
pseudo-relocation tables. Nonempty tables, dynamic TLS callbacks or unresolved
GNU archive helpers select the previous compatibility link. Inspection reads
only the headers and table prefixes, not another complete copy of the executable.
An explicitly requested C++ standard runtime (`stdc++` or `c++`) selects that
compatibility link before emission: Zig supplies the CRT startup for this
runtime, which cannot be combined with the standalone UCRT startup. The native
startup fixture also runs with the C++ runtime declared and checks initializer,
callback and finalizer output in Debug and Release.
Linux and Windows X64 keep their regular managed Zig bootstrap link. These paths receive only
the resolved package archives, declared Apple frameworks, and named system
libraries. Provider archives are production artifacts and must not retain
sanitizer-runtime dependencies. These paths do not compile foreign sources and
do not define a stable Silex object format or ABI.

The direct Windows ARM64 startup is cross-emitted locally. Its native gate
uses a fresh disposable SDK cache and an archive checking initializers, TLS on
two threads, Unicode arguments and finalization in Debug and Release. Until
that gate passes on the exact candidate, cross-emission establishes neither
Windows execution correctness nor a native latency gain.

Package platform adapters may call a raw function-table entry through
`C.call<func(...) T>`. Semantic analysis records its checked C signature in
portable IR, and each native backend lowers the indirect call with the same
target ABI rules as a named boundary function.

## Emit Linux X64 programs

The Linux X64 backend owns a distinct Silex call convention, encodes X64
instructions directly and writes an ELF64 container without section headers
or an external linker when no package boundary is referenced. Boundary calls
instead use a relocatable ELF object and the bootstrap linker. Its integer,
control-flow, class, aggregate, dynamic-list mutation,
string/boolean/integer output, scalar floating-point arithmetic, baseline SSE
`float32` pairs, and `getrandom` vertical slice executes under Alpine. Calls
use the same eight-register-plus-stack policy for direct, indirect and
dynamic dispatch. Other machine operations remain explicit encoder errors
until the differential corpus covers them.

Mutable globals are currently appended to the bootstrap image, so its single
load segment is temporarily executable and writable. A dedicated writable
data segment is required before the X64 container is hardened.

## Emit Linux ARM64 programs

The Linux ARM64 backend shares the private ARM64 machine convention while
owning a distinct AArch64 system boundary. Direct builds write an `EM_AARCH64`
ELF64 executable; package Boundary builds write an AArch64 relocatable ELF
object with `CALL26`, page, and low-page relocations before invoking the native
Zig linker. Linux service calls use `x8` and `svc #0`, including output,
mapping, unmapping, time, random seed, process identity, exit, and the internal
recursive mutex.

The float formatting, deep-copy, and cycle-collection runtimes are embedded as
linked AArch64 ELF payloads. Deep-copy receives AAPCS64 allocation and release
callbacks emitted by the Linux backend, so its memory boundary uses the same
checked system-call stubs as generated Silex code. The payloads' complete
relative load-segment layout and page congruence are preserved inside the
generated image, so their internal PC-relative references do not leak into the
Silex machine IR or enclosing object format.

`silex setup` installs the native AArch64 Zig linker on this host. Shadercross
has no upstream native Linux ARM64 archive yet and is deliberately not replaced
with an emulated X64 tool; full GFX support remains outside this backend slice.
The `ubuntu-24.04-arm` portability job verifies the real host architecture,
Debug and Release against the interpreter, the common native corpus, package
Boundary calls and the clean-home setup path.

## Emit Windows programs

The Windows emitters write PE32+ for X64 and ARM64, including deterministic
import descriptors, lookup tables and IAT entries for UCRT heap operations and
system boundaries such as `ProcessPrng`. The direct writer's import table can
retain virtual-memory symbols even when object allocation calls only
`calloc`/`free`; symbol presence alone does not identify the executed allocator.
X64 uses the Win64 boundary registers and ARM64 shares the
instruction encoder while substituting the Windows allocation boundary. The
Windows X64 path shares the Linux X64 list, output, stack-argument and
baseline SSE pair instruction coverage while adapting system calls to
imported Win32/UCRT functions.

Package-boundary builds use COFF objects, Win64 or Windows ARM64 C ABI calls,
and the bootstrap linker with the selected archives and system libraries.
The X64 bootstrap image likewise keeps its combined code/global section
writable until PE emission gains a distinct data section. Windows X64 and
Windows ARM64 are verified by the native portability workflow. A Linux X64
support job cross-builds the ARM64 compiler and Boundary provider as an
ephemeral workflow artifact. The `windows-11-arm` job checks their PE/COFF
machine `0xaa64`, executes the compiler and every Debug and Release program
natively, and verifies the declared Windows X64 setup tools under the system
compatibility layer. The Boundary callback crosses the Windows ARM64 C ABI.
The release workflow also distributes and installs the Windows ARM64 archive;
its distribution smoke is distinct from the broader portability corpus above.

## Lower the built-in macOS boundary

The `macos-arm64` target can lower one verified C ABI contract declared in
Silex as `MacOS.lib_system.write`. After portable composition, the target maps
it to its internal Darwin provider and emits the `libSystem` load command,
`_write` symbol, binding stream and GOT directly. Only the typed `Interop`
declaration is exposed to binding authors; the target mechanism does not
change the language's internal calling convention.

Dynamic-list append on X64 transfers a uniquely owned allocation to its result
when the stored byte capacity fits the new element. Otherwise it allocates
geometrically and preserves copy-on-write snapshots through the existing
ownership callbacks. The mechanism is shared by macOS, Linux and Windows X64.
X64 list elements retain their eight-byte machine slots, including float32;
logical sample counts do not describe physical reserved bytes. The portable
`LargeCollectionGrowth.sx` fixture checks a million float32 elements, shared
snapshots and subsequent mutation, alongside the owning-element fixtures.

## Floating writes and the ARM64 integer cache

The stack-only ARM64 emitter caches scalar integer copies in two scratch
registers. Floating constants, unary operations and arithmetic write their
stack homes through a separate path, so they terminate that cache region.
A later integer copy of the same reused slot must reload the newly written
bits. This rule applies to Darwin, Linux and Windows ARM64 emission; X64 does
not use this cache. The machine regression covers float32/float64 constants,
negation and arithmetic independently of register placement.

ARM64 collection loads distinguish compact float32 storage from wide eight-byte
cells. A resident scalar or odd tail in wide storage loads the complete cell,
matching the paired load path; its floating-point register does not imply a
32-bit payload. Machine regressions cover scalar and three-leaf float64 reads,
and `FloatCollectionArguments.sx` exercises a wide collection value converted
and passed to a method through a temporary aggregate on every native target.

`zig build test-debug-copies -Demit-native-probes=true` writes six independent Linux/Windows ARM64
probes under `.zig-cache/native-scalar-cache`, using the production object writers
and linker. The native portability workflow
supplies the explicit build role; ordinary unit tests only check encoding and
host execution, without spawning cross-linkers. Probe generation uses the exact
Zig executable selected by the build graph rather than searching `PATH`. The workflow
executes the Linux probes locally and transfers the exact PE probes from its
Windows bootstrap builder to the ARM64 runner. Each output is compared with
its expected bits, and the executable architecture is checked before launch.
