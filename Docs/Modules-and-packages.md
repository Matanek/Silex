# Modules and packages

Module and package composition is resolved before semantic lowering reaches a
native backend.

## Resolve sources and package graphs

Package manifests locate no source by consumer-provided path. The resolver
derives canonical local, workspace-link, user-link, and installed locations
from package identities, builds a single-version dependency graph, and
enforces direct visibility.

Each manifest selects one physical source directory with `sources`, defaulting
to `Module`. The resolver removes that directory from canonical module names
and applies the same leaf below the portable, active platform, and exact
target roots. A loose invocation without `Package.json` keeps its entry-owned
implicit source root.

Compiler gates restrict user package discovery with
`SILEX_USER_PACKAGE_ALLOWLIST=STD`. That filter does not remove workspace
links: loose sources still include those links implicitly. In an isolated
multi-package test workspace, establish the gate's minimal link set before
starting it, preserve the original link files and restore them before consumer
checks. Change only links owned by that test workspace. A correct consumer
graph does not establish isolation of the language corpus; check both contexts.

A valid `@Name.sx` basename is an invisible physical atom of the logical
module represented by its directory. All atoms of that module are composed
before semantic lowering while retaining file-local imports, declarations
and provenance. Their basenames never enter module paths or LSP module
results; `@Module.sx` is a convention with no distinct compiler privilege.

## Resolve extensions and suites

An exact namespace extension may carry a `suite` installation permission.
The registry expands only a package explicitly requested by registered name
with `--suite`, and selects independently released members whose parent
dependency accepts that exact release. Suite selection adds no
package-composition dependency and is never inferred from a wildcard.

In an interactive terminal, registry installation reports lookup, package
resolution, release acquisition, and installation for transitive
dependencies and, only when requested, exact suite members. One active line
updates in place while completed packages remain as durable results. A
selected package release is processed once across the complete dependency
and requested suite graph. A failed suite member becomes a durable result and
does not prevent independent members from being installed. After visiting
the complete requested suite, the command returns a nonzero status without
repeating the durable interactive diagnostics. Redirected executions do not
gain progress output and instead receive one combined failure diagnostic.

## Enforce namespace ownership and visibility

A parent package remains authoritative over every module in its namespace.
When it and an authorized child package provide the child's exact principal
module, the parent is canonical and composition fails unless the parent's
exact extension policy carries `merge`. An enabled merge adds distinct public
declarations while retaining their package owners; duplicate public names
and every deeper exact-module collision remain deterministic errors, and
neither module nor package visibility crosses the boundary implicitly.

Module interfaces preserve structured declaration identities (owner, module,
name and complete parameter signature), the required parameter count that
defines their effective call signatures, public nominal structures, fields,
and constructor and method signatures. Default expressions remain source
semantics resolved in their declaring module. Public reexports add a visible
façade name to these identities without copying declarations or creating
backend symbols. Transparent type aliases are normalized to the same portable
type before signatures and IR are built; interfaces retain only their visible
source name and canonical target. `package` visibility is checked against
package identity and the declaring package's authenticated extension
`friend` permission, while `local` is checked against preserved source-file provenance;
both are removed from public interfaces. Opaque non-public return types remain
typed without exposing their declarations or members. `public` is checked
during composition and semantic resolution; none of these visibilities is
related to Mach-O symbol export or native layout.

Synthesized collection layouts are not independent public declarations. A
fixed array may contain a module-visible element type inside that module;
when an authored signature exposes the array, visibility checking follows its
element type and rejects any narrower type that would leak through the API.
For a collection resolved in another physical atom, that element is interpreted
in the declaring atom's type table, not the caller's table. Unrelated private
types in the caller therefore cannot change the signature's visibility.

Calls retaining an expression or nominal-type receiver keep their member name
through project rewriting. Composition qualifies only receiver-free calls through
lexical imports; semantic member lookup selects instance, static and protocol
methods from the receiver type. Arguments and receiver expressions are still
rewritten before this boundary.

## Collect catalog contributions

Umbrella catalog contributions are discovered only in an active named
package's portable principal module. Discovery skips tokenization for the
catalog check when the source lacks the literal spelling `contribute`.
The lexer still verifies every potential match, including occurrences in
comments, strings and longer identifiers. The target package manifest authenticates
each open catalog, and the contributor must declare that target package as a
direct dependency. Composition accepts only public reexports whose declaration
provider is owned by the contributor. Ownership follows the exact source
provider, including when a child adds a declaration to a parent-owned principal
module through an authorized `merge`. Conflicting aliases or child namespaces
are rejected deterministically. Contributions become ordinary reexport
bindings before semantic lowering; they inject no declarations, executable
code, runtime registry, namespace permission or backend concept into the
target module.

## Build the active semantic closure

Source discovery records every provider needed for deterministic name and
namespace lookup, but discovery alone does not make a provider executable.
The compiler deeply parses the entry module and its active dependency closure.
An ordinary private `use` activates its target immediately because the loaded
module may refer to that binding from any declaration body.

Public reexports and authenticated catalog contributions keep a lighter
in-memory surface. The compiler lexically indexes direct public declaration
names to validate an exported binding without parsing the provider's bodies.
It loads the complete provider when an active type, call, field access or
qualified path crosses that binding. Ambiguous surfaces, chained reexports and
invalid targets also load enough of the chain to preserve the established
diagnostic and its source position.

Discovering a catalog contribution may already parse its principal source file
while leaving that provider outside the active closure. A parsed `Unit.program`
therefore does not imply `Unit.state == .loaded`. Typed module interfaces project
only the active closure: unused contributions remain discoverable bindings,
without requiring an interface for their inactive provider. Once referenced,
their structure, enum or function exports retain the original declaration
identity in the catalog interface.

The surface index lives only for the current compilation. If a provider later
enters the active closure, its already-read source text is reused by the full
parser. No persistent index artifact is added to `.silex`; persistent cache
retention remains a separate compilation-cache policy.
