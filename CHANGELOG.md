# Changelog

All notable changes to this project are documented here. Versions follow [Semantic Versioning](https://semver.org/) (0.x: minor versions may break).

## [Unreleased]

### Added

- `Checker.isConditionalAliasRef(id)` tells a lint rule that a type is an unexpanded reference `Name<args>` to a conditional alias of the file, whose result is not known. ([ericsssan/ez#127](https://github.com/ericsssan/ez/issues/127))
- `Checker.depthLimitStatus()` reports stack-budget cuts with a per-file count and the first affected query location. The CLI reports incomplete types on stderr, and the oracle includes a stack-limit hit count. ([#47](https://github.com/ericsssan/ez-checker/issues/47))
- `Checker.canParseHere()` tells a module resolver whether enough of the running query's stack budget is left to parse a module. The CLI uses it: a dependency is parsed only while enough of the budget is left. ([#91](https://github.com/ericsssan/ez-checker/issues/91))
- `Checker.noteImportDepthCut()` lets a module resolver report that its own import-depth limit prevented an answer. Call it before returning null so the active query keeps affected types only provisionally. ([#96](https://github.com/ericsssan/ez-checker/issues/96))

### Fixed

- `new Set([k])` and `new Set(t)` keep a declared literal type (`Set<"a">`), as TypeScript does. Literals written in the call still widen. ([#109](https://github.com/ericsssan/ez-checker/issues/109))
- Direct function and constructor type alias declarations display their names through namespace exports and in `declare namespace`, `declare module`, and `declare global` blocks. ([#106](https://github.com/ericsssan/ez-checker/issues/106))
- Const-asserted defaults retain their literal types in inferred object parameter properties and flat bindings with an empty initializer or a resolved primitive source member. Where applicable, the literal joins the source member's type. Ordinary defaults still widen. ([#106](https://github.com/ericsssan/ez-checker/issues/106))
- `import.meta` makes a file a module for global augmentation checks, so its local wrapper interfaces stay scoped to that file. ([#115](https://github.com/ericsssan/ez-checker/issues/115))
- The Oracle reports the path and read error for each unreadable selected `.types` baseline, then fails the sweep with a count of failed reads. ([#43](https://github.com/ericsssan/ez-checker/issues/43))
- Explicit type arguments now carry through local interface inheritance chains. Local class chains also carry through primitive keywords, literals, and the derived class's own unconstrained type parameters, including array and parenthesized forms. ([#65](https://github.com/ericsssan/ez-checker/issues/65))
- Interfaces with more than eight direct bases retain their bases and inherited named members. Class chains retain inherited members beyond the old 32-class limit in either query order. The checker still reports cuts when inheritance resolution reaches the stack budget. Interface diamonds list a shared named member once. ([#65](https://github.com/ericsssan/ez-checker/issues/65))
- The CLI keeps value and declared-type import fallbacks at its 64-hop limit only for the running query, allowing a later query with a shorter import path to resolve the dependency. ([#96](https://github.com/ericsssan/ez-checker/issues/96))
- Narrowing under long `&&` and `||` guards is faster and uses less memory. ([#53](https://github.com/ericsssan/ez-checker/issues/53))
- A string, number, boolean, bigint or symbol now has some of the members the checked file adds to its wrapper interface (or to `Object`), in `declare global` or at the top level of a script, under names the lib does not declare. Only a member declared once, with keyword and literal types, is typed: no generics, references to other types, object types, overloads, accessors, or quoted or computed names, and the interface has no `extends` and no quoted or computed member. Anything else is left as before. ([#112](https://github.com/ericsssan/ez-checker/issues/112))
- Narrowing long optional chains (`if (a?.b?.c…) a?.b?.c…`) is much faster: its time no longer grows quadratically or worse with the number of parts. ([#107](https://github.com/ericsssan/ez-checker/issues/107))
- `new Map`, `new Set`, `new WeakMap`, `new WeakSet` and `new Promise` without written type arguments now show them, as tsc infers them: from the constructor argument (array literals, arrays, tuples, strings, sets, maps and iterables; a `Set` or `WeakSet` of an array or tuple infers as before), else from the contextual type, else the default (`Set<unknown>`, `WeakMap<WeakKey, any>`; `Set<any>` in JS files, which now show arguments too). `new Map()` is always `Map<any, any>`. A Promise infers only from its contextual type: an executor's `resolve` calls are not read, and the name stays bare when the `resolve` parameter is annotated. Inside a callback, a contextual type that still names a type parameter is ignored. It also stays bare where an argument can't be told. ([#36](https://github.com/ericsssan/ez-checker/issues/36))
- A parameter with a default is optional only when no required parameter follows it; otherwise its type in the signature includes `undefined`. `?` on a destructured parameter, defaults written in type-only signatures and the name of a function type alias now display as tsc does. A literal default in a type-only signature also types an unannotated parameter. Binding patterns with defaults keep their nested properties and mark defaulted ones optional; some still differ from tsc in where `?` appears. ([#35](https://github.com/ericsssan/ez-checker/issues/35))
- An argument is contextually typed by its parameter's type without `undefined` and `null`, so callbacks and tuple literals passed to a `T | undefined` parameter are typed from `T`.
- A member, element or signature that a primitive value (or a union of them) provably lacks gives `any` as tsc does, not `unknown`: reading it, calling the value or using `new` on it. So does a literal-key element of `{}`. A missing member or signature gives `any` only where the source spells the primitive out: a literal, a cast to a primitive type, or a variable that is annotated with primitive keywords or literals (or initialized from one of these) and is not passed to a call. Any other receiver, such as a call result, a property or a callback parameter, stays `unknown`. A generator function contextually typed by a generator or iterable return takes its `TNext` from it (`any` when omitted). ([#37](https://github.com/ericsssan/ez-checker/issues/37))
- A conditional type distributed over a union resolves each branch without `infer` bindings once instead of once per member.
- Pointers and slices read from the type store (`TypeStore.get`, `idsOf`, `propsOf`, `signaturesOf` and the signature-param accessors) stay valid as the store grows. The store keeps outgrown buffers until it is freed, so it can hold more memory than before.
- A recursive conditional type alias instantiated directly in a type annotation no longer expands without end: an instantiation met again inside its own expansion stays the reference `Name<args>`, with limits of 50 nested instantiations and 1,000 instantiations of an alias inside itself for arguments that differ at every level. `Checker.resolveDeclaredTypePub` returns null for a conditional alias whose declared body is, or has as a union or intersection member, a reference to a conditional alias, and the checker does not follow such a reference either: a property or element read or written through it is `any`, so lint rules see `any` there, also under a lib type's name (`Array`, `Record`, `RegExpMatchArray`), and `keyof` does not expand it: in a union, `keyof` takes the keys of the other members. ([ericsssan/ez#127](https://github.com/ericsssan/ez/issues/127))
- The stack budget applies to every public call that builds types, not only `typeOf`: a deep interface or alias chain asked for through `exportedTypeOf`, `resolveDeclaredTypePub` or `resolveTypeNode` is cut and counted. Checkers of imported modules share the budget of the query that asked them, and what any of them builds from a cut is kept only for the running query: the checker that was asked drops those results when the outermost query returns, and a checker of an imported module at its next use after that. A successfully resolved imported declared type can stay cached across a native-stack cut. A later query in the file where the cut occurred can complete the declaration, and fresh checkers along the import path can pick up the completed type. ([#91](https://github.com/ericsssan/ez-checker/issues/91))
- A type cut short by the stack budget is no longer kept when an import cycle asks a module again while it is still answering, so a later query with a larger budget completes it. ([#94](https://github.com/ericsssan/ez-checker/issues/94))
- A declared type cut short by the stack budget while it was built outside a `typeOf` query (`exportedTypeOf`, `resolveDeclaredTypePub`) is no longer kept, so a later query in the same file can complete it. Within a query it is built once and reused instead of being rebuilt at every reference. ([#47](https://github.com/ericsssan/ez-checker/issues/47))
- CLI text output escapes every Unicode format (Cf) character, U+206A–U+206F and the variation selectors supplement (U+E0100–U+E01EF), which were printed raw before. ([#70](https://github.com/ericsssan/ez-checker/issues/70))
- The import disk fallback opens a file by its checked real path with O_NOFOLLOW on every component, so a directory swapped for a symlink after the root check can no longer make it read a file outside the root. ([#70](https://github.com/ericsssan/ez-checker/issues/70))
- Display names built for `typeof X` types are pooled once per distinct name, so re-checking the same code in a long-running host no longer grows memory on every call. ([#46](https://github.com/ericsssan/ez-checker/issues/46))
- The per-call display and property names listed in #75 (`typeof import("x")`, `typeof <namespace>`, escaped property names, destructured parameter names, `[Symbol.x]` keys) are pooled once per distinct name too, so re-checking grows the string pool less. ([#75](https://github.com/ericsssan/ez-checker/issues/75))
- The remaining per-call names from #77 (`typeof` refs, `[expr]` keys, cross-module and namespace `typeof A.B` names, alias-qualified and `import("…").X` names, module specs, generic alias displays, typed-array `from` overloads, `<S extends …>` prefixes) are pooled once per distinct name as well. ([#77](https://github.com/ericsssan/ez-checker/issues/77))
- The checker no longer leaks the heap names it hands the type store: decoded string literals, folded template literals, negative and non-decimal bigint literals, utility-alias displays (`Partial<…>`) and overload type-parameter names are now pooled and freed with the checker. A new test checks these cases on `std.testing.allocator`. ([#26](https://github.com/ericsssan/ez-checker/issues/26))

### Changed

- `Checker.depth_limit_trips` is now `u64` (was `u32`). ([#47](https://github.com/ericsssan/ez-checker/issues/47))
- The `Checker` fields `type_of_depth`, `decl_build_depth` and `query_node` are replaced by `in_query` and `query_origin`. ([#91](https://github.com/ericsssan/ez-checker/issues/91))
- The `Checker` fields `cut_marks` and `query_trips_start` are removed: the count of cuts is now kept per running query, shared by its checkers. ([#94](https://github.com/ericsssan/ez-checker/issues/94))
- es_parser bumped to v0.2.15, which no longer leaks diagnostics from speculative TS parses (es-parser #124). The fuzz smoke test now runs every seed on `std.testing.allocator` instead of an arena, so parser and checker leaks both fail it. Both dependencies are clean fetches of tagged releases with no local patches, and the stale es_parser 0.2.14 and zbc 0.1.3 vendored copies are removed. ([#26](https://github.com/ericsssan/ez-checker/issues/26), [#27](https://github.com/ericsssan/ez-checker/issues/27))
- zbc bumped to 0.1.4, the version es_parser v0.2.15 pins, fetched from the release tarball (`archive/refs/tags/v0.1.4.tar.gz`). Note: the zbc git tag `v0.1.4` resolves to a commit whose `build.zig.zon` says version 0.2.0 and hashes differently, so it does not match the tarball es_parser pins; ez-checker uses the tarball URL so both resolve to one package.
- es-parser now rejects nesting deeper than 400 levels with a `maximum nesting depth` diagnostic. The deep-chain tests use 350-deep `?:` and `=` chains, assert the parser error at 2,000, and reach the checker's stack-limit cut through a 5,000-link declaration chain instead of 5,000 nested calls. Conformance improved slightly (match +19, wrong −18); ratchet floors raised.

## [0.2.0] - 2026-12-13

### Added

- `ez-checker` command-line tool: `ez-checker types <file>...` prints every expression's type (`--baseline` for tsc's `.types` layout), `ez-checker type <file>:<line>:<col>` prints the innermost expression at a position (`--json` too); `--target` and `--no-strict` options; release binaries. ([#54](https://github.com/ericsssan/ez-checker/pull/54))
- CLI input limits: `--max-file-size` and `--max-total-size` budgets, refusal of binary files, and a report for imports whose letter case differs from the file on disk. Release archives are checksummed in the build job and verified before publishing. ([#61](https://github.com/ericsssan/ez-checker/pull/61))

### Changed

- Module objects render as `typeof import("<spec>")` instead of `any` (CommonJS `exports`, `module.exports = class …`, `require("./m")` in JS, `export * as ns from "./m"`). ([#42](https://github.com/ericsssan/ez-checker/pull/42))
- The conformance oracle uses TypeScript 7 (tsgo, pinned at v7.0.2) as its reference; ratchet floors are set from the tsgo run. ([#55](https://github.com/ericsssan/ez-checker/pull/55))
- Long left-leaning expression chains are typed bottom-up, and other recursion is bounded by a stack budget (`CheckerOpts.max_stack_bytes`, default 4 MiB), so files with thousands of chained links no longer crash with SIGSEGV. ([#44](https://github.com/ericsssan/ez-checker/pull/44))
- Default `--max-total-size` lowered to 8 MiB; documented memory use is up to about 200x the input size. ([#69](https://github.com/ericsssan/ez-checker/pull/69))

### Fixed

- `narrowLogicalSpine` memoizes only when the whole query had no stack-budget trip. ([#59](https://github.com/ericsssan/ez-checker/pull/59))
- Exponential memory on `class Cn extends Cn-1` chains, and a `type_pos_depth` overflow. ([#64](https://github.com/ericsssan/ez-checker/pull/64))
- Use-after-free of `typeof X` names for value-position uses of classes, namespaces and imports. ([#66](https://github.com/ericsssan/ez-checker/pull/66))
- Quadratic time on member-path guard chains (`o.a && o.a && …`) and on very long source lines in `ez-checker types`. ([#68](https://github.com/ericsssan/ez-checker/pull/68))
- CLI imports of a FIFO, device or unreadable file are reported and exit 1 instead of becoming `any`; the source is opened once (no stat-then-open race) with `O_NONBLOCK`/`O_NOCTTY`; a directory matching an import candidate is skipped. ([#69](https://github.com/ericsssan/ez-checker/pull/69))

### Security

- Use-after-free on crafted input: cached `typeof X` types could point at freed names (see Fixed). ([#66](https://github.com/ericsssan/ez-checker/pull/66))
- Denial of service on crafted input: stack overflow on long expression chains, exponential memory on `extends` chains, quadratic time on member-path guard chains (see Changed and Fixed). ([#44](https://github.com/ericsssan/ez-checker/pull/44), [#64](https://github.com/ericsssan/ez-checker/pull/64), [#68](https://github.com/ericsssan/ez-checker/pull/68))
- CLI input is bounded by per-file and total size budgets, binary files are refused, and release checksums are verified before publishing (see Added). ([#61](https://github.com/ericsssan/ez-checker/pull/61))
- CLI imports of a FIFO or device are reported instead of read, and the stat-then-open race is gone (see Fixed). ([#69](https://github.com/ericsssan/ez-checker/pull/69))
- CLI output escapes more invisible and bidirectional format characters (U+200B–U+200F, U+2028/U+2029, U+FEFF and others). ([#69](https://github.com/ericsssan/ez-checker/pull/69))

[0.2.0]: https://github.com/ericsssan/ez-checker/compare/v0.1.1...v0.2.0
