# Oracle test suite

ez-checker's **true test suite** is its conformance against the TypeScript
compiler's own test corpus — the same corpus TypeScript uses to test itself.
The compiler is the ground-truth oracle. No hand-written assumptions, no
cherry-picking: every `.types` baseline records the type the compiler inferred
for every expression, and the suite checks ez-checker against all of them at once.

## The reference — TypeScript 7 (tsgo)

The oracle scores against **TypeScript 7, the Go compiler ("tsgo")**, which now
lives in `microsoft/TypeScript` under `tsc/`. The pin is in
`oracle/baseline.lock`:

| key | value |
| --- | --- |
| `reference_tag` | `v7.0.2` |
| `reference_commit` | `1e4744d68260a7cb91b62b12edc3f6a2187faaf1` — baselines in `tsc/testdata/baselines/reference/submodule/{compiler,conformance}/*.types` (12,155 files) |
| `reference_cases_commit` | `4d4f005c8541e0255a9d8791205fdce326e462bc` — the `tsc/_submodules/TypeScript` gitlink at that commit; `tests/cases` sources, read only for `// @option` lines |
| `reference_sha256` | sha256 of the baseline set (below) |

Fetch it (sparse, blobless, ~120 MB, into the git-ignored `tsgo/`):

```
oracle/fetch-tsgo.sh
```

#### `reference_sha256` recipe

This is the single definition; `fetch-tsgo.sh` and `referenceSha256` in
`oracle.zig` implement it, and ts-conformance's `corpus.lock` copies it.

1. **Path list:** in `tsc/testdata/baselines/reference/submodule` at the pinned
   commit, every regular file whose name ends in `.types` directly inside
   `compiler/` or `conformance/` (not in subdirectories), written as
   `<suite>/<file>`, e.g. `compiler/arrayLiteral1.types`.
2. **Order:** sorted bytewise (`LC_ALL=C sort`).
3. **Lines:** for each path, `<hex>  <suite>/<file>\n` — the file's sha256 as
   64 lowercase hex digits, two spaces, the path, a newline (`shasum -a 256`
   text format).
4. **Hash:** sha256 of the concatenated lines, as 64 lowercase hex digits.

```
cd tsgo/baselines/tsc/testdata/baselines/reference/submodule
find compiler conformance -maxdepth 1 -type f -name '*.types' | LC_ALL=C sort |
  tr '\n' '\0' | xargs -0 shasum -a 256 | shasum -a 256
```

`oracle/fetch-tsgo.sh` and `zig build test-oracle` verify the hash against the
pin. To print the computed hash, run `zig build run-oracle -- --reference-sha256`
from the repository root. The ts-conformance `corpus.lock` uses the same
hash recipe.

**Moving the pin** (a release tag only): edit `reference_tag`,
`reference_commit` and `reference_cases_commit` in the lock (the only lines
edited by hand), run `oracle/fetch-tsgo.sh --no-verify --print`, then
`zig build save-baseline`, which rewrites the lock with the new hash and floors.
Say in the PR that the numbers moved because the reference did.

### The tsc 6 reference (transition)

The tsc 6 baselines in the `typescript/` submodule (`microsoft/TypeScript`
`7539c04d`) are still supported. Run `git submodule update --init typescript`
before `zig build run-oracle -- --ref tsc` (or use `ORACLE_REF=tsc`).
CI gates the tsgo results. The README includes tsc 6 figures for comparison.
To list rows where the two reference compilers infer different types, snapshot
both and diff them:

```
zig build oracle-snapshot -- tsc.tsv --ref tsc
zig build oracle-snapshot -- tsgo.tsv
zig build oracle-ref-diff -- tsc.tsv tsgo.tsv
```

TypeScript's own list of accepted tsc 6 → tsgo baseline changes is
`tsc/testdata/submoduleAccepted.txt` (fetched alongside the baselines).

## The gate — `zig build test-oracle`

The headline test (the `test` block in `oracle.zig`) checks that `tsgo/` is
exactly the pinned reference and sweeps every `.types` file in it. It compares
inferred expression types for evaluated sections and fails the build under
these conditions:

- `reference_sha256` differs from the swept baselines — wrong reference
- `match` drops below `match_min` — fewer correct answers
- `wrong` rises above `wrong_max` — more wrong concrete answers
- `prim_match` drops below `prim_match_min`, `prim_wrong` rises above `prim_wrong_max`
- `sections_eval` drops below `sections_eval_min` — sections silently stopped evaluating
- any section raises a pipeline error — `sections_errored` must be 0

Selected `.types` input read failures are reported separately from section
pipeline errors. The sweep applies `ORACLE_FILTER`, `ORACLE_SKIP`, and
`ORACLE_LIMIT` before attempting reads. Each failed read counts toward the
limit and prints the baseline path and I/O error. The sweep continues through
the selected files, then reports the total number of read failures and returns
`BaselineReadFailed` before printing partial conformance totals or writing
updates to `oracle/baseline.lock`.

It's a **one-way ratchet**. `oracle/baseline.lock` is **tool-generated** (apart
from the pin lines above) — after a verified improvement, run:

```
zig build save-baseline
```

This re-runs the tsgo sweep and overwrites the lock with the current numbers.
The equivalent executable flag is `zig-out/bin/oracle --save-baseline`. Saving
requires a full tsgo sweep. When updating the README, use the all-types and
primitive correct counts and totals from the verified sweep. Compare the
correct counts with `match_min` and `prim_match_min` in the lock. The lock's
snapshot comments can predate its gate values.

Use `zig build refresh-baseline-snapshot` to update the three observed
statistics lines under `Full corpus snapshot`. The command requires a full
sweep of the pinned tsgo reference and preserves all other comments, pins and
ratchet thresholds. The executable flag is `--refresh-baseline-snapshot`.

The whole oracle is one file, `oracle.zig` at the repo root: its `test` block is
the gate (`test-oracle`) and its `main()` is the executable (`run-oracle` /
`save-baseline`).

## Ad-hoc runs — `zig build run-oracle`

The same sweep as a standalone executable that prints the full report instead of
asserting — for scoped runs, debugging, or inspecting mismatches.

```
zig build run-oracle
```

### How it works

A `.types` baseline interleaves each source line with `>expr : type` entries —
one for every expression the compiler typed. tsc 6 also writes an underline
line under each entry:

```
=== file.ts ===
var x11 = foo([{a:0}]);
>x11 : string
>    : ^^^^^^
>foo([{a:0}]) : string
>             : ^^^^^^
...
```

tsgo writes the same entries without the `>    : ^^^^` underline lines:

```
=== file.ts ===
var x11 = foo([{a:0}]);
>x11 : string
>foo([{a:0}]) : string
```

Every `.types` file is split into its `=== name ===` sections (single- and
multi-section baselines are handled uniformly), and each code section is
evaluated in its own language (`.ts`/`.tsx`/`.d.ts`/`.mts`/`.cts`/`.js`/`.jsx`).
Per section, the sweep:

1. **Reconstructs the effective source** from the non-`>` lines. This is
   *exactly* the text the baseline's `expr` fragments were sliced from, so
   parsing it makes AST node line-numbers and node source-text line up with the
   baseline with **zero realignment** — no need to read the original `.ts` or
   guess at stripped `// @directives`.
2. **Extracts each `(expr, type)`**. Both exprs *and* types can contain
   `" : "` (ternaries, conditional types, casts), so the boundary needs care:
   - **tsc 6**: the underline's first `^` column.
   - **tsgo** (no underline): with a single `" : "` there is no choice.
     Otherwise every `" : "` is tried; a split *fits* when its type side is
     well-formed (brackets balance; outside quotes every `" : "` closes an
     earlier `" ? "` — the printer emits `" : "` only in conditional types) and
     its expr side occurs verbatim in the source starting at some column of the
     entry's line (line breaks removed, as the walker does). One fit is used;
     several are counted as **ambiguous split** (leftmost scored); none as
     **unmatched split** (leftmost well-formed type scored). Both stay in the
     denominator, and the report also prints the rate without them.
   - **Self-check**: every `--ref tsc` run re-runs the tsgo splitter on tsc 6
     rows and compares with the underline. At this pin: 642,140 rows, 0
     ambiguous; 123 disagreements, of which ~120 are tsc 6's *underline* being
     off on non-ASCII lines (it counts UTF-16 units, the file is UTF-8 —
     e.g. it splits `console.log(𝑀 + 𝑚) : void` as `console.log(𝑀 + 𝑚` / `) : void`) and 2 are the splitter guessing wrong on
     error-recovery types (`(asyncIterable: any, : any, …)`).
     `ORACLE_SPLIT_DEBUG=1` prints each case.
3. **Runs ez-checker** and builds a `(line, node-source-text) → type` map over
   all AST nodes, using exact full-subtree spans (`node_end_toks` for the end,
   leftmost-leaf recursion for the start).
4. **Compares** each baseline expression's reference type against
   ez-checker's — a **normalised** exact match (unions and intersections
   sorted): members are sorted on
   both sides (top-level unions and intersections, `(A | B)[]`,
   `Name<A | B>`; nested unions are compared as printed), since ez-checker's
   union order is not the compiler's.

### Reading the output — nothing is hidden

```
 sections            : total, evaluated, skips by reason, and pipeline errors
 baseline expressions: every >expr:type entry in the evaluated sections
   correct           : correct / baseline expressions
   wrong concrete    : ez inferred a different concrete type
   coverage gap      : ez inferred error/unknown/any
   no ez node        : no comparable node
   ambiguous anchor  : conflicting ez nodes

 primitive subset    : every primitive/literal-typed expression — fully bucketed:
   ├─ correct        : ez == tsc                         ← the conformance number
   ├─ wrong concrete : ez = a different concrete type    ← divergence / bug
   ├─ coverage gap   : ez = error/unknown/any            ← unmodeled (admits it doesn't know)
   ├─ no ez node     : no comparable node                ← anchoring / coverage gap
   └─ ambiguous      : conflicting ez nodes
```

The **primitive subset** is the meaningful metric — the slice of the language
ez-checker is built to model — and its buckets *sum to the whole subset*, so
the denominator can't be quietly shrunk to flatter the rate. Conformance =
`correct / primitive-subset`. The honest failure modes are split out: **wrong
concrete** is where ez confidently disagrees with the reference (real bugs); **coverage
gap** and **no ez node** are where ez doesn't (yet) model or anchor a
construct. Structural gaps — non-code sections, over-large sources, ambiguous
anchors — are all counted and printed rather than dropped silently.

After the summary the report is **verbose by default**: a conformance-by-language
table (`ts`/`d.ts`/`tsx`/`js`/`jsx`), then three breakdowns — *wrong concrete*,
*coverage gap*, and *no ez node* — each grouped by `tsc type category → ez type
category`, sorted by frequency, with a concrete `file: expr  want … got …`
example per row. This shows *where* ez diverges systematically (e.g. "ez returns
`string` for `typeof x`", "ez can't model `union` returns"), not just how often.

### Env knobs

| Variable          | Effect                                             |
|-------------------|----------------------------------------------------|
| `ORACLE_FILTER=s` | Only files whose name contains `s`                 |
| `ORACLE_SKIP=a,b` | Skip files whose name contains any listed substring |
| `ORACLE_LIMIT=N`  | Stop after `N` files                               |
| `ORACLE_PROGRESS=1`| Print each file as it's processed (locating hangs) |
| `ORACLE_REF=tsc`  | Score against tsc 6 instead of tsgo (`--ref tsc`)  |
| `ORACLE_DIR=path` | Use a different baseline directory (for debugging)  |
| `ORACLE_SPLIT_DEBUG=1` | Print best-guess splits (tsgo) / split self-check disagreements (tsc) |

The type comparison is self-contained from the `.types` files; the original
`tests/cases` sources are read only for their `// @option` directives.
