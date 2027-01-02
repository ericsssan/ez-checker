# ez-checker

[![CI](https://github.com/ericsssan/ez-checker/actions/workflows/ci.yml/badge.svg)](https://github.com/ericsssan/ez-checker/actions/workflows/ci.yml)
[![TypeScript 7 corpus (normalised)](https://img.shields.io/badge/TypeScript_7_corpus_(normalised)-85.7%25-brightgreen)](#conformance)
[![primitive types](https://img.shields.io/badge/primitive_types-91.5%25-brightgreen)](#conformance)

A reimplementation of the TypeScript type checker. Just the type system: infer the type of any expression, resolve declarations, narrow through control flow. No emit, no diagnostics, no `tsconfig.json`.

Originally extracted from the [Ez](https://github.com/ericsssan/Ez) linter, but the type inference engine is general-purpose — usable by linters, compilers, language servers, or any tool that needs to reason about TypeScript types.

Built on [es-parser](https://github.com/ericsssan/es-parser). Written in Zig.

---

## Try it

The `ez-checker` CLI prints the types ez-checker infers, no Zig code needed.

**Build.** Use Zig `0.17.0-dev.1970+67f39b551`, the version pinned in
[`build.zig.zon`](build.zig.zon).

```sh
zig build cli -Doptimize=ReleaseFast
./zig-out/bin/ez-checker --help
```

The examples below use `ez-checker` on your PATH and run from
[`tests/cli/fixtures`](tests/cli/fixtures).

**Every expression in a file.** Given `main.ts`:

```ts
import { greet, users, User } from "./util";

const message = greet("world");
const first = users[0];
const adults = users.filter(u => u.age >= 18).map(u => u.name);

function describe(u: User | undefined) {
    if (u === undefined) return "nobody";
    return `${u.name} (${u.age})`;
}
```

```console
$ ez-checker types main.ts
=== main.ts ===
1:10  greet : (name: string) => string
1:17  users : User[]
1:24  User : any
3:7   message : string
3:17  greet("world") : string
3:17  greet : (name: string) => string
3:23  "world" : "world"
4:7   first : User
4:15  users[0] : User
4:15  users : User[]
4:21  0 : 0
5:7   adults : string[]
5:16  users.filter(u => u.age >= 18).map(u => u.name) : string[]
...
8:9   u === undefined : boolean
8:9   u : User | undefined
8:15  undefined : undefined
8:33  "nobody" : "nobody"
9:12  `${u.name} (${u.age})` : string
9:15  u.name : string
9:15  u : User
9:26  u.age : number
9:26  u : User
```

Each row is `line:col  expression : type`, in source order (outer expressions
before the ones inside them). Columns are 1-based and count characters.
`--baseline` prints the layout of tsc's `.types` baselines instead (each source
line, then `>expression : type` for the expressions starting on it), so the
output can be diffed against tsc's:

```console
$ ez-checker types --baseline util.ts
=== util.ts ===
export interface User {
    name: string;
    age: number;
}

export function greet(name: string): string {
>greet : (name: string) => string
>name : string
    return `Hello, ${name}!`;
>`Hello, ${name}!` : string
>name : string
}
...
```

**The type at one position** (the innermost expression there):

```console
$ ez-checker type main.ts:5:58
main.ts:5:56  u.name : string
```

**JSON.** `--json` works with both commands:

```console
$ ez-checker type --json main.ts:4:7
{"file":"main.ts","line":4,"column":7,"expression":{"line":4,"column":7,"endLine":4,"endColumn":12,"text":"first","type":"User"}}
```

`ez-checker types --json` prints `{"files":[{"file","errors","expressions":[…]}]}`
with the same fields per expression.

**Multiple files.** Every file is checked as its own module. A relative import
(`./util`, `../lib/x.js`) resolves to the other file's exported types, whether
that file is named on the command line or found on disk next to the importer
(`.ts`, `.tsx`, `.d.ts`, `.js`, `.jsx`, `index.*`). Files on disk are only read
from the working directory, the directories of the given files, and any
`--root <dir>` (symlinks are followed before that check). Imports outside those
roots stay unresolved. A query can follow up to 64 nested imports. A later
query with a shorter import path can resolve a dependency skipped at that limit.
The CLI uses `any` for package imports (`node_modules`) and `tsconfig.json` paths.

**Options.** Files are checked as `strict: true` with `target: esnext`
(`--no-strict`, `--target es5…esnext` to change); `.js`/`.jsx` files read JSDoc
types. Exit status is 0 on success, 1 when a file can't be read or has syntax
errors (types are still printed for what parsed, errors go to stderr), and 2 on
a usage error. Input is capped at `--max-file-size` (default 8 MiB per file)
and `--max-total-size` (default 8 MiB per run); peak memory is up to about
200x the bytes read, depending on the input. An import that names a file over
the cap, a binary file, or the right file with different letter case is
reported and exits 1. es-parser caps recursive parsing at 400 levels. If it
reports `maximum nesting depth (400) exceeded`, the CLI exits 1 and can still
report types for expressions in the recovered syntax tree. The CLI prints a
`type results are incomplete` note on stderr for each file where the checker
hits its native-stack budget, including imported files. This note leaves the
exit status unchanged.

---

## What it implements

**Expression inference**
Literals, template literals, arrays, objects, functions, classes, binary/unary operators, ternary, assignments, await, sequence, casts (`as`, `satisfies`, `!`).

**Type resolution**
Primitives, arrays, tuples, union, intersection, object types, function types, `typeof`, `keyof`, indexed access (`T[K]`), mapped types, conditional types (including `infer`), template literal types, generic type references, recursive type aliases.

**Utility types**
`Partial`, `Required`, `Readonly`, `Pick`, `Omit`, `Exclude`, `Extract`, `NonNullable`, `Record`, `ReturnType`, `Parameters`, `Awaited`, `ConstructorParameters`, `InstanceType`.

**Control-flow narrowing**
Null/undefined checks, `typeof` guards, `instanceof` and type predicates (`x is T`) where the test holds, discriminated unions, truthiness, assignment narrowing and early-return narrowing, on plain variables of a union type in the common forms. A variable declared `unknown` is not narrowed, and property paths such as `o.m` often are not.

**Declarations**
Variables, functions (with overloads), classes (instance + static, inheritance), interfaces (extends, call/construct signatures, index signatures, declaration merging), type aliases, enums (numeric, string, mixed), namespaces (declaration merging), imports.

**Cross-file resolution**
Optional. Implement `ModuleResolver` and set `Checker.module_resolver` to resolve types from imported modules lazily.

---

## Conformance

Measured against the TypeScript compiler itself: for every expression in the [microsoft/TypeScript](https://github.com/microsoft/TypeScript) test corpus, ez-checker infers a type and compares it against the `.types` baseline the compiler emits for that same expression.

The reference is **TypeScript 7 (the Go compiler, "tsgo")** at `v7.0.2` (`1e4744d6`), pinned with its sha256 in `oracle/baseline.lock`. The metric is a **normalised exact match (unions and intersections sorted)**: type strings must be equal after sorting union and intersection members on both sides (top-level, `(A | B)[]` and `Name<A | B>`; nested ones are compared as printed), because ez-checker does not reproduce the compiler's member order. Every baseline expression stays in the denominator, including those ez-checker has no node or no type for.

| Metric (normalised: unions and intersections sorted) | Reference | Correct | Total | Rate |
| --- | --- | --- | --- | --- |
| All expression types | **tsgo v7.0.2** | 508,896 | 593,681 | **85.7%** |
| Primitive types (sub-metric) | **tsgo v7.0.2** | 306,519 | 334,917 | **91.5%** |
| All expression types | tsc 6 (`7539c04d`) | 562,926 | 657,474 | 85.6% |
| Primitive types (sub-metric) | tsc 6 (`7539c04d`) | 340,051 | 372,262 | 91.3% |

The tsgo rows use the verified CI sweep. The tsc 6 rows are historical comparison figures. The corpora differ (tsgo has baselines for 12,155 test variants, tsc 6 for 14,016), so the totals differ too. Of the 593,466 rows present in both, **7,995 have a different type in tsc 6 and tsgo** (after normalisation); those rows are reference changes, not ez-checker bugs, and ez-checker matches the tsc 6 type on 2,789 of them. tsgo baselines have no underline to separate expression from type, so the oracle resolves the split against the source; 4 rows could not be confirmed that way and are scored on a best guess (`oracle/README.md` has the details and the splitter's self-check against tsc 6).

A ratchet (`oracle/baseline.lock`) records the tsgo floors; `zig build test-oracle` fails if the reference does not match the pin or any metric regresses, and CI enforces it on every push and pull request. Fetch the reference with `oracle/fetch-tsgo.sh`, sweep the corpus with `zig build run-oracle` (`-- --ref tsc` for tsc 6), and raise the floor after a genuine gain with `zig build save-baseline`. See [the oracle guide](oracle/README.md) for which lock fields to use when updating the table.

---

## Known gaps

Some of what the checker still does not do:

- `declare module` / `declare global` augmentation is only partial. A primitive gets a member the checked file adds to `String`, `Number`, `Boolean`, `BigInt`, `Symbol` or `Object` under a name the lib lacks, only when it is declared once with keyword and literal types (no generics, type references, object types, overloads or accessors) in an interface with no `extends` and no quoted or computed member. Augmentations in other files and other receivers such as arrays, functions and `window` are not covered, and general module augmentation does not merge
- Cross-file resolution (opt-in via `ModuleResolver`) does not cover import-equals aliases, `node_modules` packages, or CommonJS `exports` shapes
- JS-file semantics: a prototype-based constructor (`C.prototype.m = ...`, no `this.x` in the body) is not recognised as class-like, and plain JS functions have no polymorphic `this` type
- `new Map`, `Set`, `WeakMap`, `WeakSet` and `Promise` infer their type arguments from the argument, then the contextual type, without modelling the lib constructor overloads. A `Set` or `WeakSet` of an array or tuple takes its element type. A declared literal type is kept where an annotation, a type assertion or the written return type of a non-generic function declaration gives it, and a literal written in the call widens. Some declared literals still widen, for example one returned by a method or by a function-typed variable. `new Map()` is always `Map<any, any>`, and a Promise executor infers nothing: the name stays bare when its `resolve` parameter is annotated, or when an uncontextualised Promise is returned from a callback. The name also stays bare when the argument's element type is not known (for example `Object.entries` of a `Record`, or a `.map` returning pairs), when it can't be told whether a literal in a Map entry widens (an imported constant, a generic call's result), or when Map entries have no common type that can be worked out. A `new Set()` inside the entries of another constructor gets no contextual type
- Overload resolution is simpler than TypeScript's. For a call to a function by its declared name, or to a class or interface method, ez-checker takes the first overload that has a parameter, or a rest parameter, for each argument and whose parameter types, as declared and without inferring type parameters, do not refuse the arguments. It does not check that every required parameter gets an argument, and an argument whose fit is undecided is not refused. An overload that an argument only probably does not fit is taken when no other accepts the call. An overload is also passed over when a callback takes fewer parameters than its type requires and some overload has a type parameter in its return type. If none is accepted, the call gets the return type of the first overload without a type-guard parameter, or `any` when that one has too few parameters. The choice does not account for spread arguments, `this` parameters or arguments past the sixteenth. Overloaded methods of a type literal and tagged templates always take the first overload, and calls through an overloaded call-signature type give `any`
- Global built-in types are hand-curated (globals, DOM, `Intl`, `Temporal`, typed arrays). Anything unmodelled resolves to an opaque named type rather than a structural one — there is no full `lib.dom` / `lib.es*` ingest
- Corpus-wide, ~8% of expressions still yield no type at all and ~5% yield one that differs from the reference; `zig build run-oracle` prints the breakdown by category

Implemented since this list was first written: `ConstructorParameters<T>` and
`InstanceType<T>`, `as const` on object literals, optional-chaining `| undefined`,
`==` / `!=` narrowing, `throw` narrowing, and class + interface declaration
merging.

---

## Usage

Use Zig `0.17.0-dev.1970+67f39b551`. Add ez-checker to your
`build.zig.zon` dependencies:

```zig
.dependencies = .{
    .ez_checker = .{
        .url = "https://github.com/ericsssan/ez-checker/archive/6f05de301576e18f5aab722516489ae22e30c5a4.tar.gz",
        .hash = "ez_checker-0.2.0-AwFnOogkIAA1TUG661jLbBFtjQBq3WfGTvtHZXrgotnW",
    },
},
```

For a local checkout, use `.ez_checker = .{ .path = "../ez-checker" }`.
ez-checker already pins es-parser 0.2.15 at commit
`5e8d6245551b840f51bd96b5529dd151fbafa67d`. Import the parser module from
ez-checker so the AST and semantic result types match the ones `Checker.init`
expects.

In `build.zig`:

```zig
const ez_checker_mod = b.dependency("ez_checker", .{
    .target = target,
    .optimize = optimize,
}).module("ez-checker");

your_module.addImport("ez_checker", ez_checker_mod);
your_module.addImport("es_parser", ez_checker_mod.import_table.get("es_parser").?);
```

The [consumer smoke test](tests/consumer/smoke.zig) shows how to pass the parsed
AST and semantic result to the checker.

---

## API

```zig
const ez = @import("ez_checker");
const Checker  = ez.Checker;
const types    = ez.types;

// Init from an already-parsed file. The fourth argument is `CheckerOpts`
// (language, target/lib, strictness); `.{}` takes the defaults.
var checker = try Checker.init(allocator, &ast, &semantic_result, .{});
defer checker.deinit();

// Optional: wire cross-file resolution.
checker.file_path      = "/abs/path/to/file.ts";
checker.module_resolver = my_module_cache.resolver();

// Query the type of any expression node.
const ty: types.TypeId = checker.typeOf(node_index);

// Classify the result.
if (types.isAny(&checker.store, ty))          { /* any */ }
if (types.containsAny(&checker.store, ty))    { /* any somewhere inside */ }
if (types.isAssignableTo(&checker.store, src, dst)) { /* assignable */ }
```

### Incomplete results

After querying a file, call `checker.depthLimitStatus()`. Its `incomplete()`
method reports whether the native-stack budget cut any queries short. Fixed
depth and capacity limits, including the CLI's import-depth limit, are
outside this status. The `hits` count can include multiple native-stack cuts
from one query. `first_query_offset` is the byte offset of the query that first
hit the budget in that checker. It points to the node's main token or, for a
query by name such as `exportedTypeOf`, to the name's declaration or its place
in the import (0 for any other name, such as one bound by
`import * as ns`). It is `null` until a hit occurs.

A type that was cut, or built from one by any checker in the same query, serves
only that query, so a later query that needs less stack can still complete it.
The checker you asked drops such types when the outermost query returns. A
checker of an imported module keeps them until its next use after that, so that
the running query builds them once. This holds in import cycles too. An
imported declared type, and what is built from it, is the exception (see
below).

Each checker is tied to the AST passed to `Checker.init`. To reuse the same
variable for another file, call `deinit` and assign a fresh `Checker.init`
result. The new checker starts at zero.

A cut is counted only by the checker it happened in. With a custom module
resolver, read the status on each checker the resolver uses: an importing
checker can return a type that was cut in a dependency while its own status
reports zero hits. Even a small dependency can be cut when the importer first
asks for it deep in its own stack. A successfully resolved imported declared
type stays cached even if it was cut by the native-stack budget. The importer
can request an imported value again. A value typed using a cached declaration
can still carry its cut result. To pick up the completed declaration, use
fresh checkers for the importer and every intervening module on the import
path. The checker where the cut occurred can complete the declaration on a
later query with enough stack.

A resolver can call `Checker.noteImportDepthCut()` before refusing an import
so the checker keeps affected results only for the running query. The CLI does
this at its import-depth limit. A later query with a shorter import path can
retry with the existing checkers.

An explicit `CheckerOpts.max_stack_bytes` budget is measured from the outermost
call that can build types: `typeOf`, `exportedTypeOf`, `exportedValueTypeOf`,
`resolveDeclaredTypePub`, `resolveTypeNode` and the other type queries. Calls
nested in it do not start a new budget, and neither do the calls a module
resolver makes on other checkers on the same thread: they share the running
one, or use their own `max_stack_bytes` if that leaves less. The host must leave
at least the budget of native stack available below the outermost call, plus
`CheckerOpts.stack_margin_bytes` for work between checks. The default uses the
remaining thread stack minus that margin where supported, and a fixed fallback
budget elsewhere.

### `ModuleResolver`

Implement this to enable cross-file type resolution:

```zig
fn resolveImpl(
    ctx: *anyopaque,
    from_dir: []const u8,
    module_spec: []const u8,
    export_name: []const u8,
    local_store: *types.TypeStore,
    gpa: std.mem.Allocator,
) ?types.TypeId {
    const cache: *MyCache = @ptrCast(@alignCast(ctx));
    return cache.resolve(from_dir, module_spec, export_name, local_store, gpa);
}

fn moduleSourceImpl(
    ctx: *anyopaque,
    from_dir: []const u8,
    module_spec: []const u8,
) ?[]const u8 {
    const cache: *MyCache = @ptrCast(@alignCast(ctx));
    return cache.source(from_dir, module_spec);
}

checker.module_resolver = .{
    .ctx               = @ptrCast(my_cache),
    .resolve_fn        = &resolveImpl,
    .module_source_fn  = &moduleSourceImpl,
    // Optional: types for imported VALUES (functions, variables). Same
    // signature as `resolve_fn`; implement it with the exporting module's
    // `checker.exportedValueTypeOf(export_name)`. Without it, value imports
    // are `any`. `src/cli.zig` has a complete resolver.
    .resolve_value_fn  = &resolveValueImpl,
};
```

A resolver that parses modules on demand should call `Checker.canParseHere()`
before it does, and return `null` without caching that answer when it is false.
The CLI does the same: a dependency is parsed only while enough of the budget is
left. A refusal counts as a cut, on the checker whose query started last, and the
checker that needed the module asks again in a later query.

---

## License

MIT
