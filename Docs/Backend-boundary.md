# Boundary between portable IR and compilation backends

Silex chooses a compilation backend only after source analysis, package
composition, specialization, and typed portable IR construction. Both `native`
and `llvm` therefore receive the same program contract; neither backend parses a
different language or repairs missing semantic information after the choice.

## Guarantees carried by portable IR

Portable IR identifies every value and operation with an explicit Silex type.
Function signatures, structures, enumerations, protocols, optionals,
collections, references, globals, package boundaries, and source positions are
resolved before backend lowering. Control flow uses typed blocks and explicit
transfers rather than backend labels or registers.

Observable effects also remain explicit. Calls, package-boundary calls, output,
assertions, panics, mutex operations, checked arithmetic, conversions, bounds
checks, and memory accesses cannot be silently reordered across one another.
Aliasing is conservative unless a shared optimizer proves a narrower relation.

Ownership and lifetime are instructions in the common program. Retains, drops,
deep copies, collection replacement, class finalization, captures, and borrowed
references keep their source semantics through optimization. A backend supplies
the storage and runtime mechanism, but it may not infer away an ownership event
without the same proof required by the shared optimizer.

Numeric operations preserve their declared width, signedness, overflow policy,
conversion checks, floating-point precision, NaN behavior, and signed zero.
Release optimization is applied to this portable contract before either
backend-specific lowering. Debug sends the closed portable program directly to
the selected backend.

## Ownership at the frontend transfer

Before releasing the frontend arena, both compilation routes copy the complete
backend input into the backend arena. `BackendTransfer` recursively copies typed
structures, tagged union payloads, optionals, arrays and ordinary slices. Scalar
bits and identifiers remain unchanged; every nested slice gets owned storage.
Unsupported pointer shapes fail compilation of the bootstrap toolchain instead
of silently borrowing frontend memory.

This in-memory ownership transfer performs no text serialization or parsing. It
does not alter persistent cache formats, source checks, optimizer verification,
IR identity or target ABI. The lifetime regression compares complete JSON values
with the historical transfer and reads provider, boundary and source descriptors
after releasing the frontend arena, then executes the transferred console IR.

## Responsibilities owned by each backend

The native backend lowers portable IR to the shared machine IR, applies the
target's register and instruction policies, emits the platform object or image,
and links the native runtime and package artifacts. Its register representation,
stack layout, calling convention, object writer, and embedded runtime layouts
are private native decisions.

Instruction fusion must preserve every path that reevaluates an operation.
When a loop backedge repeats a fused comparison, it must read the live source
operands of the fusion rather than an intermediate slot whose definition was
elided. The ARM64 parity-loop regression exercises this boundary with both
signed and unsigned values and with either comparison direction.

ARM64 failure guards reserve two instructions so resolving a handler never
moves later code or data. If the handler lies within −262144 to +262143 words
of the first instruction, the original predicate branches directly to it and
a NOP occupies the second slot. Otherwise the inverted predicate skips an
imm26 branch on success. The long displacement is relative to the second
instruction. Both forms preserve flags, registers and failure status. Only
explicit failure fixups can select the short form. CFG branches retain their
own rules. Darwin, Linux and Windows share the encoding. The long-guard
regression checks emission for all three and execution on its native host.

The LLVM backend serializes the same closed IR to LLVM IR, runs the qualified
LLVM optimizer and code generator, then links its formatting runtime and the
same resolved package artifacts. LLVM types, aggregate reserves, private heap
headers, target data layout, attributes, and generated calling convention are
adapter decisions. They do not redefine Silex types or become a package ABI.

An unsupported operation is a backend refusal. Explicit `--backend llvm` never
executes a native implementation of the rejected function, and explicit
`--backend native` never invokes LLVM. The reference interpreter remains a
separate semantic oracle selected by `silex interpret`.

## Stable contract without a frozen representation

Tests at this boundary compare source observables and exercise both lowerings.
Cache keys include backend, compiler identity, target, configuration, sources,
package artifacts, and the qualified LLVM version where applicable. This makes
backend transitions inspectable without exposing the serialized IR or cache
format as a compatibility promise.

The portable IR schema, LLVM adapter layouts, native machine IR, and runtime ABI
may still evolve together with their tests. Stability means preserving typed
semantics and explicit responsibilities, not freezing an internal file format
or making two backend layouts identical.

## Variant storage and floating register inference

Enum payload slots have no uniform scalar type across variants. A slot used for
a float by one variant can hold a collection pointer in another. Native float
affinity must stop at enum storage instead of propagating backward through a
payload copy and then forward into another variant. The shared ARM64/X64
inference keeps those storage slots unclassified and infers each extracted
payload from its own typed operations. `Tests/Native/EnumPayloadFloats.sx`
protects this boundary; LLVM keeps its own typed lowering.
