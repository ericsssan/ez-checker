// Type representation for the Ez TS type checker.
//
// Design constraints:
//   * Types live in a TypeStore arena (no individual frees).
//   * TypeId is a u32 index; .none is the sentinel for "not yet computed".
//   * Singletons for the common scalar types live at fixed slots [0..N) so
//     hot-paths can compare TypeIds directly without a flag dispatch.
//   * Composite types (union, intersection, object, function, array, tuple,
//     reference) carry payload slices stored in side-arrays so the base
//     struct stays small and uniform.

const std = @import("std");

pub const TypeId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn toInt(self: TypeId) u32 {
        return @backingInt(self);
    }
    pub fn fromInt(i: u32) TypeId {
        return @fromBackingInt(@intCast(i));
    }
    pub fn eq(a: TypeId, b: TypeId) bool {
        return @backingInt(a) == @backingInt(b);
    }
};

pub const TypeKind = enum(u8) {
    // ── scalars (every instance points at the singleton slot) ──
    any,
    unknown,
    never,
    null_t,
    undefined_t,
    void_t,
    number,
    string,
    boolean,
    bigint,
    symbol,
    object_keyword, // the bare `object` keyword (non-primitive)
    /// TS "intrinsic error type" — used when a type reference doesn't
    /// resolve to any declared name (`let v: NotKnown`).  Rules fire
    /// `error*` messageIds on these.
    error_t,

    // ── literals ───────────────────────────────────────────
    string_literal,
    number_literal,
    bigint_literal,
    boolean_literal,

    // ── composite ──────────────────────────────────────────
    union_t,
    intersection_t,
    /// Anonymous object type — `{ a: number; b: string }`.  Properties live
    /// in `object_props` at [extra_start .. extra_end).
    object_t,
    /// Function/method/constructor — signatures in `signatures` at
    /// [extra_start .. extra_end).
    function_t,
    /// Array<T> / T[].  extra_start = element TypeId (single slot).
    array_t,
    /// readonly T[] / ReadonlyArray<T>.  extra_start = element TypeId.
    readonly_array_t,
    /// [A, B, C].  Element TypeIds at [extra_start .. extra_end).
    tuple_t,
    /// Rest element inside a tuple type annotation: `...T[]`.
    /// list_data.start = single slot holding the wrapped array TypeId.
    rest_t,
    /// Named reference: Foo, Foo<T>, etc.  `name` holds the textual name,
    /// type args at [extra_start .. extra_end).  Used pre-resolution and
    /// for type-parameter references that we can't resolve fully.
    type_ref,
    /// Type parameter binding (T inside `function<T>(...)`).
    type_param,
};

/// Side-array of TypeIds — used by union/intersection/tuple/function args.
pub const TypeIdList = struct {
    start: u32,
    end: u32,

    pub const empty: TypeIdList = .{ .start = 0, .end = 0 };

    pub fn len(self: TypeIdList) u32 {
        return self.end - self.start;
    }
};

pub const ObjectProp = struct {
    name: []const u8,
    type_id: TypeId,
    optional: bool = false,
    readonly: bool = false,
    /// True when the property was declared via `method() {}` syntax
    /// (class method_def or object-literal method) — distinguishes
    /// `this`-binding methods from arrow-property fields.  Used by
    /// `unbound-method` to detect potential this-loss when methods are
    /// passed around.
    is_method: bool = false,
    /// True when the property is a class field whose initializer is a
    /// `function() {}` expression — distinguishes the two messageIds in
    /// `@typescript-eslint/unbound-method`: fn-property → "unbound",
    /// method_def → "unboundWithoutThisAnnotation".
    is_fn_property: bool = false,
    /// True when the member carries the `static` modifier (lives on the class
    /// constructor / static side).  Lets `unbound-method`'s `ignoreStatic`
    /// option see the modifier via the facade's synthesized declaration.
    is_static: bool = false,
    /// For index signature props (name == "[]" / "[]L" / "[]U"): the key
    /// parameter name from the declaration (e.g. "key" in `[key: string]`).
    /// Empty string for synthetic/backward-compat "[]" entries — those are
    /// skipped during type rendering so only the declared form is displayed.
    index_key_name: []const u8 = "",
    /// True when the index signature key type is `number` (vs string/symbol).
    index_key_is_number: bool = false,
    /// True when the index signature key is written as a template literal type,
    /// so it does not accept every string.
    index_key_is_pattern: bool = false,
    /// True when this property's key came from a SINGLE-quoted string literal
    /// in source (`{ 'a-b': 1 }`). tsc preserves the source quote character when
    /// rendering a quoted key, so the renderer emits `'…'` instead of `"…"`.
    /// Only meaningful when the key actually needs quoting.
    key_single_quoted: bool = false,
    /// Divergent get/set accessor: `type_id` holds the getter (READ) type — the
    /// type tsc displays on plain references — while `write_type_id` holds the
    /// setter (WRITE) parameter type used at simple-assignment targets
    /// (`obj.p = v`). Only meaningful when `has_write_type` is set; otherwise the
    /// read and write types coincide (plain field or same-typed accessor).
    has_write_type: bool = false,
    write_type_id: TypeId = ID_ANY,
    /// A get accessor with no paired set accessor: the property is read-only, so
    /// assigning to it is an error and tsc types the assignment target `any`.
    is_getter_only: bool = false,
};

pub const Signature = struct {
    params_start: u32, // into signature_params (TypeId slice)
    params_end: u32,
    return_type: TypeId,
    is_async: bool = false,
    is_generator: bool = false,
    /// True for a construct signature (`new (): T`) — distinguishes
    /// getConstructSignatures from getCallSignatures in the type-aware facade.
    is_construct: bool = false,
    /// For `name is X` type-predicate return types: the zero-based
    /// parameter index that's being narrowed, or 0xFFFF when this
    /// signature isn't a type guard.
    predicate_param_index: u16 = 0xFFFF,
    /// Target type for the predicate (`X` in `name is X`).
    /// Meaningful only when predicate_param_index != 0xFFFF.
    predicate_target: TypeId = .none,
    /// True when the predicate is an assertion (`asserts x` /
    /// `asserts x is X`).  Callers (rules like
    /// strict-boolean-expressions) treat the argument as being in a
    /// boolean / value-testing context.
    is_assertion: bool = false,
    /// Zero-based index of the rest parameter (`...args: T[]`), or 0xFFFF when
    /// the signature has none.  Lets the type-aware facade tell
    /// no-unsafe-argument which trailing param consumes the spread.
    rest_param_index: u16 = 0xFFFF,
    /// Fingerprint of the generic type-parameter prefix (`<T>`, `<T extends X>`),
    /// or 0 for a non-generic signature.  Generic type parameters live in a
    /// checker-side table keyed by TypeId, *not* on the Type, so without this
    /// discriminator `<T>() => void` and `() => void` hash/compare identically
    /// and dedup to one TypeId — the first writer's `<T>` prefix then leaks onto
    /// the other.  Folding the fingerprint into the type's structural identity
    /// keeps generic and non-generic (and differently-parameterized) signatures
    /// distinct.  Set by the checker before interning.
    type_param_fp: u64 = 0,
};

pub const Type = struct {
    kind: TypeKind,
    /// Tagged extra:
    ///   string_literal/number_literal/bigint_literal/boolean_literal → literal_value
    ///   union/intersection/tuple/function → list_data
    ///   object_t → object_props list
    ///   array_t/readonly_array_t → list_data.start = element TypeId
    ///   type_ref/type_param → name + type_args
    literal_value: LiteralValue = .{ .none = {} },
    list_data: TypeIdList = .empty,
    object_props: ObjectPropList = ObjectPropList.empty,
    signatures: SignatureList = SignatureList.empty,
    name: []const u8 = "",
    /// Type-alias name this type was resolved from (`type Foo = …` → "Foo"),
    /// independent of the structural `name`. Surfaced to the facade as
    /// ts.Type.aliasSymbol. Part of interning identity (see hash/eql) so an
    /// alias-tagged type stays distinct from its bare structural form.
    alias_name: []const u8 = "",
    /// The generic type arguments of the alias (`[string]` for `Box<string>`),
    /// stored structurally so substitution (`Box<T>` → `Box<string>`) can update
    /// them and re-render `alias_name`.  Empty for non-generic / untagged types.
    alias_args: TypeIdList = .empty,
    /// When non-empty, this literal is an enum *member* of the named enum
    /// (`Fruit.Apple` → enum_name = "Fruit"). Surfaced to the facade so it
    /// can OR-in ts.TypeFlags.EnumLiteral and synthesize an EnumMember symbol
    /// for no-unsafe-enum-comparison. Part of interning identity so an enum
    /// member's `0` stays distinct from a plain literal `0`.
    enum_name: []const u8 = "",
    /// DECLARATION IDENTITY of a `.type_param`: the AST node of the generic
    /// declaration that introduced it (0 when unknown).  Two parameters sharing
    /// a NAME but declared by different signatures — `wrap<T, U>` nested inside
    /// `combine<A, B, C>` — are different types, and only this separates them;
    /// the name alone lives in a file-global namespace.  Part of interning
    /// identity, but NOT observable: `eqlIgnoringOwner` collapses types that
    /// differ only by it, because TypeScript is structural.
    tp_owner: u32 = 0,

    /// True for function_t types created from overload declaration sets.
    /// Forces object-form rendering `{ (x): T; }` even for single signatures,
    /// matching tsc's output for `function f(x: T): U; function f(x: any) {}`.
    /// Part of interning identity so overload types stay distinct from
    /// structurally-identical regular function types.
    is_overload_set: bool = false,
    /// DISPLAY-ONLY override: when non-empty, the type RENDERS as this string
    /// while keeping its full structure for computation (member access,
    /// assignability, etc.).  The render/compute split — used for `typeof X`
    /// query types, which tsc displays verbatim (`typeof Foo`) but treats
    /// structurally.  Part of interning identity so a display-tagged type stays
    /// distinct from its bare structural form (and from a differently-tagged one).
    display_name: []const u8 = "",
    /// Symbol-as-identity: the namespace scope a named type's symbol is DECLARED
    /// in ("" = global). Set for user class/interface type_refs. The context-aware
    /// printer renders this qualified when the bare name is NOT accessible from
    /// the print location (`getAccessibleSymbolChain`). Part of interning identity
    /// so the same name from different scopes stays distinct.
    symbol_scope: []const u8 = "",
    /// How many trailing elements of a `.tuple_t`, not counting a rest element,
    /// are optional (`[A, B?]` → 1). Part of interning identity.
    optional_elems: u32 = 0,
};

pub const LiteralValue = union(enum) {
    none: void,
    string: []const u8,
    number: f64,
    bigint: []const u8,
    boolean: bool,
};

pub const ObjectPropList = struct {
    start: u32,
    end: u32,
    pub const empty: ObjectPropList = .{ .start = 0, .end = 0 };
    pub fn len(self: ObjectPropList) u32 {
        return self.end - self.start;
    }
};

pub const SignatureList = struct {
    start: u32,
    end: u32,
    pub const empty: SignatureList = .{ .start = 0, .end = 0 };
    pub fn len(self: SignatureList) u32 {
        return self.end - self.start;
    }
};

// ── Singleton slots (must match the order in TypeStore.init) ──
pub const ID_ANY: TypeId = @fromBackingInt(@intCast(0));
pub const ID_UNKNOWN: TypeId = @fromBackingInt(@intCast(1));
pub const ID_NEVER: TypeId = @fromBackingInt(@intCast(2));
pub const ID_NULL: TypeId = @fromBackingInt(@intCast(3));
pub const ID_UNDEFINED: TypeId = @fromBackingInt(@intCast(4));
pub const ID_VOID: TypeId = @fromBackingInt(@intCast(5));
pub const ID_NUMBER: TypeId = @fromBackingInt(@intCast(6));
pub const ID_STRING: TypeId = @fromBackingInt(@intCast(7));
pub const ID_BOOLEAN: TypeId = @fromBackingInt(@intCast(8));
pub const ID_BIGINT: TypeId = @fromBackingInt(@intCast(9));
pub const ID_SYMBOL: TypeId = @fromBackingInt(@intCast(10));
pub const ID_OBJECT_KW: TypeId = @fromBackingInt(@intCast(11));
/// "error type" — TS's representation of an unresolved or
/// uncomputable type (e.g. `let v: NotKnown` where `NotKnown` isn't
/// declared anywhere).  TSe's rules fire with `error*` messageIds
/// (`errorMemberExpression`, `errorComputedMemberAccess`, `errorCall`,
/// etc.) on these types in addition to firing on `any`.
pub const ID_ERROR: TypeId = @fromBackingInt(@intCast(12));

pub const SINGLETON_COUNT: u32 = 13;

/// Map an Ez `TypeKind` to the TypeScript `ts.TypeFlags` bitmask value the
/// type-aware lint rules classify on (via `ts-api-utils` `isTypeFlagSet`).
/// This is the core of the JS `ts.Type` facade — the facade reads this flag
/// and the structural accessors instead of running tsc.  Values are the
/// stable `ts.TypeFlags` constants.
pub fn tsTypeFlags(kind: TypeKind) u32 {
    // NOTE: these are the bundled `typescript` package's actual ts.TypeFlags
    // values (verified at runtime) — NOT the historical/standard layout. The JS
    // rules compare `type.flags & ts.TypeFlags.X`, so these MUST match what
    // `require("typescript")` exposes or every flag check except Any/Unknown
    // silently fails. (Facade-only; native rules read TypeKind, not these.)
    return switch (kind) {
        .any => 1, // Any
        .unknown => 2, // Unknown
        .undefined_t => 4, // Undefined
        .null_t => 8, // Null
        .void_t => 16, // Void
        .string => 32, // String
        .number => 64, // Number
        .bigint => 128, // BigInt
        .boolean => 256, // Boolean
        .symbol => 512, // ESSymbol
        .string_literal => 1024, // StringLiteral
        .number_literal => 2048, // NumberLiteral
        .bigint_literal => 4096, // BigIntLiteral
        .boolean_literal => 8192, // BooleanLiteral
        .object_keyword => 131072, // NonPrimitive ("object" keyword)
        .never => 262144, // Never
        .type_param => 524288, // TypeParameter
        // Object-ish kinds all carry the Object flag (Array/tuple/function are
        // object types; type_ref resolves to a named object/class).
        .object_t, .function_t, .array_t, .readonly_array_t, .tuple_t, .type_ref, .rest_t => 1048576, // Object
        .union_t => 134217728, // Union
        .intersection_t => 268435456, // Intersection
        // TS's intrinsic error type behaves like `any` for rule purposes.
        .error_t => 1, // Any
    };
}

fn literalEql(a: LiteralValue, b: LiteralValue) bool {
    return switch (a) {
        .none => b == .none,
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        .number => |n| b == .number and n == b.number,
        .bigint => |s| b == .bigint and std.mem.eql(u8, s, b.bigint),
        .boolean => |x| b == .boolean and x == b.boolean,
    };
}

/// Structural hash/eq context for type interning.  Two `Type`s are equal when
/// their kind, literal value, name, and the *contents* behind their pool
/// ranges (list_data / object_props / signatures) match — pool offsets differ
/// between independently-built but structurally-identical types, so we compare
/// dereferenced content, not the raw `{start,end}` ranges.  Children are
/// already-interned canonical TypeIds, so child comparison is by value.
pub const InternContext = struct {
    store: *const TypeStore,

    pub fn hash(self: InternContext, id: TypeId) u64 {
        const t = &self.store.types.items[id.toInt()];
        var h = std.hash.Wyhash.init(@backingInt(t.kind));
        switch (t.literal_value) {
            .none => {},
            .string => |s| h.update(s),
            .number => |n| h.update(std.mem.asBytes(&n)),
            .bigint => |s| h.update(s),
            .boolean => |b| {
                const x: u8 = @intFromBool(b);
                h.update(std.mem.asBytes(&x));
            },
        }
        h.update(t.name);
        if (t.tp_owner != 0) h.update(std.mem.asBytes(&t.tp_owner));
        h.update(t.alias_name);
        h.update(t.display_name);
        h.update(t.symbol_scope);
        for (self.store.idsOf(t.alias_args)) |a| {
            const av = a.toInt();
            h.update(std.mem.asBytes(&av));
        }
        h.update(t.enum_name);
        const ovl: u8 = @intFromBool(t.is_overload_set);
        h.update(std.mem.asBytes(&ovl));
        if (t.optional_elems != 0) h.update(std.mem.asBytes(&t.optional_elems));
        for (self.store.idsOf(t.list_data)) |c| {
            const v = c.toInt();
            h.update(std.mem.asBytes(&v));
        }
        for (self.store.propsOf(t.object_props)) |p| {
            h.update(p.name);
            const v = p.type_id.toInt();
            h.update(std.mem.asBytes(&v));
            const flags = [_]u8{
                @intFromBool(p.optional),          @intFromBool(p.readonly),
                @intFromBool(p.is_method),         @intFromBool(p.is_fn_property),
                @intFromBool(p.is_static),         @intFromBool(p.index_key_is_number),
                @intFromBool(p.key_single_quoted), @intFromBool(p.index_key_is_pattern),
            };
            h.update(&flags);
            h.update(p.index_key_name);
        }
        for (self.store.signaturesOf(t.signatures)) |s| {
            for (self.store.signatureParamsOf(s)) |pp| {
                const v = pp.toInt();
                h.update(std.mem.asBytes(&v));
            }
            for (self.store.signatureParamOptionalsOf(s)) |opt| {
                const v: u8 = @intFromBool(opt);
                h.update(std.mem.asBytes(&v));
            }
            // Parameter names are display-only (they don't affect assignability),
            // but tsc renders each function type with its own param names, so they
            // must be part of interning identity — otherwise two structurally
            // identical signatures dedup and the first writer's names leak onto
            // the other (`(s) => …` showing `n` from a contextual `(n) => …`).
            for (self.store.signatureParamNamesOf(s)) |pn| h.update(pn);
            const rv = s.return_type.toInt();
            h.update(std.mem.asBytes(&rv));
            const flags = [_]u8{
                @intFromBool(s.is_async),     @intFromBool(s.is_generator), @intFromBool(s.is_assertion),
                @intFromBool(s.is_construct),
            };
            h.update(&flags);
            h.update(std.mem.asBytes(&s.predicate_param_index));
            const pt = s.predicate_target.toInt();
            h.update(std.mem.asBytes(&pt));
            h.update(std.mem.asBytes(&s.type_param_fp));
        }
        return h.final();
    }

    pub fn eql(self: InternContext, a: TypeId, b: TypeId) bool {
        if (a.eq(b)) return true;
        const ta = &self.store.types.items[a.toInt()];
        const tb = &self.store.types.items[b.toInt()];
        if (ta.kind != tb.kind) return false;
        if (!literalEql(ta.literal_value, tb.literal_value)) return false;
        if (!std.mem.eql(u8, ta.name, tb.name)) return false;
        if (ta.tp_owner != tb.tp_owner) return false;
        if (!std.mem.eql(u8, ta.alias_name, tb.alias_name)) return false;
        if (!std.mem.eql(u8, ta.display_name, tb.display_name)) return false;
        if (!std.mem.eql(u8, ta.symbol_scope, tb.symbol_scope)) return false;
        {
            const aa = self.store.idsOf(ta.alias_args);
            const ba = self.store.idsOf(tb.alias_args);
            if (aa.len != ba.len) return false;
            for (aa, ba) |x, y| if (!x.eq(y)) return false;
        }
        if (!std.mem.eql(u8, ta.enum_name, tb.enum_name)) return false;
        if (ta.is_overload_set != tb.is_overload_set) return false;
        if (ta.optional_elems != tb.optional_elems) return false;
        const la = self.store.idsOf(ta.list_data);
        const lb = self.store.idsOf(tb.list_data);
        if (la.len != lb.len) return false;
        for (la, lb) |x, y| if (!x.eq(y)) return false;
        const pa = self.store.propsOf(ta.object_props);
        const pb = self.store.propsOf(tb.object_props);
        if (pa.len != pb.len) return false;
        for (pa, pb) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name)) return false;
            if (!x.type_id.eq(y.type_id)) return false;
            if (x.optional != y.optional or x.readonly != y.readonly or
                x.is_method != y.is_method or x.is_fn_property != y.is_fn_property or
                x.is_static != y.is_static) return false;
            if (!std.mem.eql(u8, x.index_key_name, y.index_key_name)) return false;
            if (x.index_key_is_number != y.index_key_is_number) return false;
            if (x.index_key_is_pattern != y.index_key_is_pattern) return false;
            if (x.key_single_quoted != y.key_single_quoted) return false;
            if (x.has_write_type != y.has_write_type) return false;
            if (x.has_write_type and !x.write_type_id.eq(y.write_type_id)) return false;
            if (x.is_getter_only != y.is_getter_only) return false;
        }
        const sa = self.store.signaturesOf(ta.signatures);
        const sb = self.store.signaturesOf(tb.signatures);
        if (sa.len != sb.len) return false;
        for (sa, sb) |x, y| {
            if (!x.return_type.eq(y.return_type)) return false;
            if (x.is_async != y.is_async or x.is_generator != y.is_generator or
                x.is_assertion != y.is_assertion or x.is_construct != y.is_construct) return false;
            if (x.rest_param_index != y.rest_param_index) return false;
            if (x.predicate_param_index != y.predicate_param_index) return false;
            if (!x.predicate_target.eq(y.predicate_target)) return false;
            if (x.type_param_fp != y.type_param_fp) return false;
            const xpa = self.store.signatureParamsOf(x);
            const ypa = self.store.signatureParamsOf(y);
            if (xpa.len != ypa.len) return false;
            for (xpa, ypa) |m, nn| if (!m.eq(nn)) return false;
            const xoa = self.store.signatureParamOptionalsOf(x);
            const yoa = self.store.signatureParamOptionalsOf(y);
            if (xoa.len != yoa.len) return false;
            for (xoa, yoa) |m, nn| if (m != nn) return false;
            // Param names are part of identity (see hash) so each function type
            // keeps its own displayed parameter names.
            const xna = self.store.signatureParamNamesOf(x);
            const yna = self.store.signatureParamNamesOf(y);
            if (xna.len != yna.len) return false;
            for (xna, yna) |m, nn| if (!std.mem.eql(u8, m, nn)) return false;
        }
        return true;
    }
};

/// Append-only list whose elements never move out from under a reader.  Growth
/// allocates a larger buffer and retires the old one until `deinit`, so a
/// pointer or slice taken from `items` stays readable however much is appended
/// afterwards, and `appendSlice` accepts a slice of the list itself.  A held
/// pointer may address a retired copy: it does not see later in-place writes.
///
/// Capacity doubles, so the retired buffers together are smaller than the
/// live one.
pub fn StableList(comptime T: type) type {
    return struct {
        items: []T = &.{},
        capacity: usize = 0,
        retired: std.ArrayList([]T) = .empty,

        const Self = @This();

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.retired.items) |buf| gpa.free(buf);
            self.retired.deinit(gpa);
            gpa.free(self.items.ptr[0..self.capacity]);
            self.* = .{};
        }

        pub fn append(self: *Self, gpa: std.mem.Allocator, item: T) !void {
            try self.appendSlice(gpa, &.{item});
        }

        pub fn appendSlice(self: *Self, gpa: std.mem.Allocator, new: []const T) !void {
            const len = self.items.len;
            const needed = len + new.len;
            if (needed > self.capacity) try self.grow(gpa, needed);
            self.items.len = needed;
            @memcpy(self.items[len..], new);
        }

        fn grow(self: *Self, gpa: std.mem.Allocator, needed: usize) !void {
            try self.retired.ensureUnusedCapacity(gpa, 1);
            const buf = try gpa.alloc(T, @max(needed, self.capacity * 2, 16));
            @memcpy(buf[0..self.items.len], self.items);
            if (self.capacity > 0) self.retired.appendAssumeCapacity(self.items.ptr[0..self.capacity]);
            self.items.ptr = buf.ptr;
            self.capacity = buf.len;
        }
    };
}

/// Pointers returned by `get`, and slices returned by `idsOf`, `propsOf`,
/// `signaturesOf` and the signature-param accessors, stay valid until
/// `deinit`, also across later adds and appends.
pub const TypeStore = struct {
    gpa: std.mem.Allocator,
    types: StableList(Type) = .{},
    /// Structural-interning index: dedups identical types so independently-
    /// built-but-equal types share one slot.  Without it, generic/mapped-type
    /// expansion produced hundreds of thousands of duplicate types.
    intern: std.HashMapUnmanaged(TypeId, void, InternContext, std.hash_map.default_max_load_percentage) = .empty,
    /// Backing storage for TypeIdList payloads (union/intersection/tuple).
    type_id_pool: StableList(TypeId) = .{},
    /// Backing storage for object_props.
    object_prop_pool: StableList(ObjectProp) = .{},
    /// Backing storage for signature_params (TypeIds packed).
    signature_pool: StableList(Signature) = .{},
    signature_param_pool: StableList(TypeId) = .{},
    /// Parallel to signature_param_pool: source-text name for each param slot.
    /// Slices point into the AST source buffer (no allocation needed).
    /// Indexed by the same params_start..params_end range as signature_param_pool.
    signature_param_name_pool: StableList([]const u8) = .{},
    /// Parallel to signature_param_pool: whether each param is optional (has `?`
    /// or a default value).  Indexed by the same params_start..params_end range.
    signature_param_optional_pool: StableList(bool) = .{},

    /// "Committed" pool lengths — the prefix referenced by KEPT (interned)
    /// types. The dedup reclaim in `add` may only give back tail ranges that lie
    /// entirely beyond these watermarks; a range that starts before its
    /// watermark is shared with a kept type (e.g. tagAliasName copies a Type's
    /// struct, sharing its range fields) and truncating it would corrupt that
    /// kept type. Updated after every kept add.
    committed_ids: u32 = 0,
    committed_props: u32 = 0,
    committed_sigs: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) !TypeStore {
        var self: TypeStore = .{ .gpa = gpa };
        errdefer self.deinit();
        // Order MUST match the ID_* constants above.
        try self.types.append(gpa, .{ .kind = .any });
        try self.types.append(gpa, .{ .kind = .unknown });
        try self.types.append(gpa, .{ .kind = .never });
        try self.types.append(gpa, .{ .kind = .null_t });
        try self.types.append(gpa, .{ .kind = .undefined_t });
        try self.types.append(gpa, .{ .kind = .void_t });
        try self.types.append(gpa, .{ .kind = .number });
        try self.types.append(gpa, .{ .kind = .string });
        try self.types.append(gpa, .{ .kind = .boolean });
        try self.types.append(gpa, .{ .kind = .bigint });
        try self.types.append(gpa, .{ .kind = .symbol });
        try self.types.append(gpa, .{ .kind = .object_keyword });
        try self.types.append(gpa, .{ .kind = .error_t });
        // Register singletons so a stray `add(.{ .kind = .number })` etc.
        // dedups to the canonical ID_* slot rather than creating a twin.
        var i: u32 = 0;
        while (i < SINGLETON_COUNT) : (i += 1) {
            _ = try self.intern.getOrPutContext(gpa, .fromInt(i), .{ .store = &self });
        }
        return self;
    }

    pub fn deinit(self: *TypeStore) void {
        self.types.deinit(self.gpa);
        self.intern.deinit(self.gpa);
        self.type_id_pool.deinit(self.gpa);
        self.object_prop_pool.deinit(self.gpa);
        self.signature_pool.deinit(self.gpa);
        self.signature_param_pool.deinit(self.gpa);
        self.signature_param_name_pool.deinit(self.gpa);
        self.signature_param_optional_pool.deinit(self.gpa);
    }

    pub inline fn get(self: *const TypeStore, id: TypeId) *const Type {
        const i = id.toInt();
        if (i >= self.types.items.len) return &self.types.items[0]; // return 'any' on corrupt id
        return &self.types.items[i];
    }

    pub fn add(self: *TypeStore, ty: Type) !TypeId {
        // Tentatively append so the intern context can hash/compare it, then
        // dedup.  On a hit, discard the tentative type and reclaim the pool
        // tails it just appended (append-then-add ⇒ those ranges are the tail).
        const id: TypeId = .fromInt(@intCast(self.types.items.len));
        try self.types.append(self.gpa, ty);
        const gop = try self.intern.getOrPutContext(self.gpa, id, .{ .store = self });
        if (gop.found_existing) {
            self.types.items.len -= 1;
            // If the kept type is a function with unnamed params, enrich it with
            // names from the new type before reclaiming the new type's sig ranges.
            // This way `(number) => void` from lib defs gains the name `v` when
            // user code defines `function foo(v: number): void`.
            if (ty.kind == .function_t) {
                const kept_id = gop.key_ptr.*;
                const kept_t = &self.types.items[kept_id.toInt()];
                const kept_sigs = self.signaturesOf(kept_t.signatures);
                const new_sigs = self.signaturesOf(ty.signatures);
                if (kept_sigs.len == new_sigs.len) {
                    for (kept_sigs, new_sigs) |ks, ns| {
                        const param_count = ks.params_end - ks.params_start;
                        if (param_count == ns.params_end - ns.params_start and
                            ks.params_end <= self.signature_param_name_pool.items.len and
                            ns.params_end <= self.signature_param_name_pool.items.len)
                        {
                            for (0..param_count) |pi| {
                                const ki = ks.params_start + pi;
                                const ni = ns.params_start + pi;
                                if (self.signature_param_name_pool.items[ki].len == 0 and
                                    self.signature_param_name_pool.items[ni].len > 0)
                                {
                                    self.signature_param_name_pool.items[ki] =
                                        self.signature_param_name_pool.items[ni];
                                }
                            }
                        }
                    }
                }
            }
            // Reclaim ONLY genuinely-fresh tail ranges: the range must be the pool
            // tail AND start at/after the committed watermark. A range starting
            // before its watermark is shared with a kept type (tagAliasName copies
            // a Type's range fields without re-appending) — truncating it would
            // corrupt that kept type's data.
            if (ty.list_data.end != 0 and ty.list_data.end == self.type_id_pool.items.len and ty.list_data.start >= self.committed_ids)
                self.type_id_pool.items.len = ty.list_data.start;
            if (ty.object_props.end != 0 and ty.object_props.end == self.object_prop_pool.items.len and ty.object_props.start >= self.committed_props)
                self.object_prop_pool.items.len = ty.object_props.start;
            if (ty.signatures.end != 0 and ty.signatures.end == self.signature_pool.items.len and ty.signatures.start >= self.committed_sigs)
                self.signature_pool.items.len = ty.signatures.start;
            return gop.key_ptr.*;
        }
        // Kept: this type's pool data is now referenced — advance the watermarks.
        self.committed_ids = @intCast(self.type_id_pool.items.len);
        self.committed_props = @intCast(self.object_prop_pool.items.len);
        self.committed_sigs = @intCast(self.signature_pool.items.len);
        return id;
    }

    /// Append the given TypeIds to the pool and return a list pointing at them.
    pub fn appendTypeIds(self: *TypeStore, ids: []const TypeId) !TypeIdList {
        const start: u32 = @intCast(self.type_id_pool.items.len);
        try self.type_id_pool.appendSlice(self.gpa, ids);
        const end: u32 = @intCast(self.type_id_pool.items.len);
        return .{ .start = start, .end = end };
    }

    pub fn idsOf(self: *const TypeStore, list: TypeIdList) []const TypeId {
        return self.type_id_pool.items[list.start..list.end];
    }

    pub fn appendObjectProps(self: *TypeStore, props: []const ObjectProp) !ObjectPropList {
        const start: u32 = @intCast(self.object_prop_pool.items.len);
        try self.object_prop_pool.appendSlice(self.gpa, props);
        const end: u32 = @intCast(self.object_prop_pool.items.len);
        return .{ .start = start, .end = end };
    }

    pub fn propsOf(self: *const TypeStore, list: ObjectPropList) []const ObjectProp {
        return self.object_prop_pool.items[list.start..list.end];
    }

    pub const ParamRange = struct { start: u32, end: u32 };

    /// Append a slice of signature param TypeIds (and optional parallel names and
    /// optional-flags) and return a range.  `names` and `optionals` must each be
    /// the same length as `params` or empty; empty slices produce placeholders.
    pub fn appendSignatureParams(
        self: *TypeStore,
        params: []const TypeId,
        names: []const []const u8,
    ) !ParamRange {
        return self.appendSignatureParamsFull(params, names, &.{});
    }

    pub fn appendSignatureParamsFull(
        self: *TypeStore,
        params: []const TypeId,
        names: []const []const u8,
        optionals: []const bool,
    ) !ParamRange {
        const start: u32 = @intCast(self.signature_param_pool.items.len);
        try self.signature_param_pool.appendSlice(self.gpa, params);
        const end: u32 = @intCast(self.signature_param_pool.items.len);
        if (names.len == params.len) {
            try self.signature_param_name_pool.appendSlice(self.gpa, names);
        } else {
            for (params) |_| try self.signature_param_name_pool.append(self.gpa, "");
        }
        if (optionals.len == params.len) {
            try self.signature_param_optional_pool.appendSlice(self.gpa, optionals);
        } else {
            for (params) |_| try self.signature_param_optional_pool.append(self.gpa, false);
        }
        return .{ .start = start, .end = end };
    }

    pub fn signatureParamsOf(self: *const TypeStore, sig: Signature) []const TypeId {
        return self.signature_param_pool.items[sig.params_start..sig.params_end];
    }

    pub fn signatureParamNamesOf(self: *const TypeStore, sig: Signature) []const []const u8 {
        const end = sig.params_end;
        if (end > self.signature_param_name_pool.items.len) return &.{};
        return self.signature_param_name_pool.items[sig.params_start..end];
    }

    pub fn signatureParamOptionalsOf(self: *const TypeStore, sig: Signature) []const bool {
        const end = sig.params_end;
        if (end > self.signature_param_optional_pool.items.len) return &.{};
        return self.signature_param_optional_pool.items[sig.params_start..end];
    }

    pub fn appendSignatures(self: *TypeStore, sigs: []const Signature) !SignatureList {
        const start: u32 = @intCast(self.signature_pool.items.len);
        try self.signature_pool.appendSlice(self.gpa, sigs);
        const end: u32 = @intCast(self.signature_pool.items.len);
        return .{ .start = start, .end = end };
    }

    pub fn signaturesOf(self: *const TypeStore, list: SignatureList) []const Signature {
        return self.signature_pool.items[list.start..list.end];
    }

    /// Construct a function type from a single signature.  Caller passes
    /// the signature struct (with params/return already loaded into the
    /// respective pools via appendSignatureParams).
    pub fn functionType(self: *TypeStore, sig: Signature) !TypeId {
        const sigs = try self.appendSignatures(&.{sig});
        return try self.add(.{ .kind = .function_t, .signatures = sigs });
    }

    /// Deep-copy a type from another store (`src`) into this one, remapping all
    /// nested TypeIds and duplicating name/literal strings into this store's
    /// allocator.  Used for cross-module type resolution: an imported export's
    /// type, computed in its own module's store, is cloned into the importing
    /// module's store so it can be interned and rendered there.
    ///
    /// The well-known singletons (ids < SINGLETON_COUNT) are shared across all
    /// stores, so they map to themselves.  `depth` caps pathological recursion
    /// (a cyclic type resolves to `unknown` at the cap).  Generic type-parameter
    /// PREFIX strings (`<T>`) live in a checker-side side table keyed by TypeId,
    /// not on the Type, so they are NOT carried by this clone — the structural
    /// form (params/return/props) is preserved, which is what cross-module
    /// rendering needs.
    pub fn cloneTypeInto(self: *TypeStore, src: *const TypeStore, src_id: TypeId, depth: u8) error{OutOfMemory}!TypeId {
        if (src_id.toInt() < SINGLETON_COUNT) return src_id;
        if (depth > 40) return ID_UNKNOWN;
        const t = src.get(src_id);

        var nt = Type{ .kind = t.kind, .is_overload_set = t.is_overload_set, .optional_elems = t.optional_elems };
        nt.literal_value = switch (t.literal_value) {
            .string => |s| .{ .string = try self.gpa.dupe(u8, s) },
            .bigint => |s| .{ .bigint = try self.gpa.dupe(u8, s) },
            else => t.literal_value,
        };
        if (t.name.len > 0) nt.name = try self.gpa.dupe(u8, t.name);
        if (t.alias_name.len > 0) nt.alias_name = try self.gpa.dupe(u8, t.alias_name);
        if (t.display_name.len > 0) nt.display_name = try self.gpa.dupe(u8, t.display_name);
        if (t.enum_name.len > 0) nt.enum_name = try self.gpa.dupe(u8, t.enum_name);
        if (t.symbol_scope.len > 0) nt.symbol_scope = try self.gpa.dupe(u8, t.symbol_scope);

        // Nested TypeId lists (union/intersection/tuple/function/array element).
        nt.list_data = try self.cloneIdList(src, t.list_data, depth);
        nt.alias_args = try self.cloneIdList(src, t.alias_args, depth);

        // Object properties.
        if (t.object_props.len() > 0) {
            const props = src.propsOf(t.object_props);
            var buf = try self.gpa.alloc(ObjectProp, props.len);
            defer self.gpa.free(buf);
            for (props, 0..) |p, i| {
                buf[i] = p;
                buf[i].type_id = try self.cloneTypeInto(src, p.type_id, depth + 1);
                if (p.name.len > 0) buf[i].name = try self.gpa.dupe(u8, p.name);
                if (p.index_key_name.len > 0) buf[i].index_key_name = try self.gpa.dupe(u8, p.index_key_name);
            }
            nt.object_props = try self.appendObjectProps(buf);
        }

        // Signatures.
        if (t.signatures.len() > 0) {
            const sigs = src.signaturesOf(t.signatures);
            var sbuf = try self.gpa.alloc(Signature, sigs.len);
            defer self.gpa.free(sbuf);
            for (sigs, 0..) |s, i| {
                const sparams = src.signatureParamsOf(s);
                const snames = src.signatureParamNamesOf(s);
                const sopts = src.signatureParamOptionalsOf(s);
                var pbuf = try self.gpa.alloc(TypeId, sparams.len);
                defer self.gpa.free(pbuf);
                var nbuf = try self.gpa.alloc([]const u8, sparams.len);
                defer self.gpa.free(nbuf);
                for (sparams, 0..) |pid, k| {
                    pbuf[k] = try self.cloneTypeInto(src, pid, depth + 1);
                    nbuf[k] = if (k < snames.len and snames[k].len > 0) try self.gpa.dupe(u8, snames[k]) else "";
                }
                const pr = try self.appendSignatureParamsFull(pbuf, nbuf, sopts);
                sbuf[i] = s;
                sbuf[i].params_start = pr.start;
                sbuf[i].params_end = pr.end;
                sbuf[i].return_type = try self.cloneTypeInto(src, s.return_type, depth + 1);
                if (s.predicate_param_index != 0xFFFF and s.predicate_target != .none)
                    sbuf[i].predicate_target = try self.cloneTypeInto(src, s.predicate_target, depth + 1);
            }
            nt.signatures = try self.appendSignatures(sbuf);
        }

        return try self.add(nt);
    }

    fn cloneIdList(self: *TypeStore, src: *const TypeStore, list: TypeIdList, depth: u8) error{OutOfMemory}!TypeIdList {
        if (list.len() == 0) return .empty;
        const ids = src.idsOf(list);
        var buf = try self.gpa.alloc(TypeId, ids.len);
        defer self.gpa.free(buf);
        for (ids, 0..) |id, i| buf[i] = try self.cloneTypeInto(src, id, depth + 1);
        return try self.appendTypeIds(buf);
    }

    // ── Convenience constructors ──────────────────────────

    pub fn stringLiteral(self: *TypeStore, value: []const u8) !TypeId {
        return try self.add(.{
            .kind = .string_literal,
            .literal_value = .{ .string = value },
        });
    }

    pub fn numberLiteral(self: *TypeStore, value: f64) !TypeId {
        return try self.add(.{
            .kind = .number_literal,
            .literal_value = .{ .number = value },
        });
    }

    /// Re-add `lit` (a string/number literal) tagged as a member of enum
    /// `enum_name`, so the facade can surface ts.TypeFlags.EnumLiteral and an
    /// EnumMember symbol. The enum tag is part of interning identity, so the
    /// enum member stays distinct from the bare literal of the same value.
    pub fn enumMemberLiteral(self: *TypeStore, lit: TypeId, enum_name: []const u8, member_name: []const u8) !TypeId {
        var t = self.get(lit).*;
        t.enum_name = enum_name;
        t.name = member_name;
        return try self.add(t);
    }

    pub fn bigintLiteral(self: *TypeStore, value: []const u8) !TypeId {
        return try self.add(.{
            .kind = .bigint_literal,
            .literal_value = .{ .bigint = value },
        });
    }

    pub fn booleanLiteral(self: *TypeStore, value: bool) !TypeId {
        return try self.add(.{
            .kind = .boolean_literal,
            .literal_value = .{ .boolean = value },
        });
    }

    /// Whether a union member participates in subtype reduction.  Limited to
    /// array/tuple types — the common `number[] | never[]` → `number[]` case —
    /// while leaving primitives, literals, objects and named refs untouched
    /// (TS displays many of those unreduced and broad absorption risks
    /// surprising collapses).
    fn subtypeReducible(self: *const TypeStore, id: TypeId) bool {
        return switch (self.get(id).kind) {
            .array_t, .readonly_array_t, .tuple_t => true,
            else => false,
        };
    }

    pub fn unionOf(self: *TypeStore, members: []const TypeId) !TypeId {
        // Flatten + dedup (cheap: most unions are small).
        var buf = std.ArrayList(TypeId).empty;
        defer buf.deinit(self.gpa);
        for (members) |m| {
            if (m.eq(ID_NEVER)) continue; // `T | never` = `T`
            const t = self.get(m);
            if (t.kind == .union_t) {
                for (self.idsOf(t.list_data)) |inner| {
                    try self.addUniqueStructural(&buf, inner);
                }
            } else {
                try self.addUniqueStructural(&buf, m);
            }
        }
        // `true | false` → `boolean`: TypeScript collapses the full boolean
        // literal union to the base type before any base-type absorption below.
        {
            var has_true = false;
            var has_false = false;
            for (buf.items) |m| {
                const t = self.get(m);
                if (t.kind == .boolean_literal) {
                    if (t.literal_value.boolean) has_true = true else has_false = true;
                }
            }
            if (has_true and has_false) {
                var w: usize = 0;
                var inserted = false;
                for (buf.items) |m| {
                    if (self.get(m).kind == .boolean_literal) {
                        if (!inserted) {
                            buf.items[w] = ID_BOOLEAN;
                            w += 1;
                            inserted = true;
                        }
                    } else {
                        buf.items[w] = m;
                        w += 1;
                    }
                }
                buf.shrinkRetainingCapacity(w);
            }
        }
        // Literal absorption: a literal is subsumed by its broad primitive base
        // when both appear in the union — TS collapses `'a' | string` to `string`
        // (and `Str.A | string` to `string`). Required for no-unsafe-enum-
        // comparison's `Enum | string` / `Enum | number` exemption (an enum whose
        // members are absorbed by their base primitive is no longer an enum type).
        {
            var has_string = false;
            var has_number = false;
            var has_boolean = false;
            var has_bigint = false;
            for (buf.items) |m| {
                if (m.eq(ID_STRING)) has_string = true else if (m.eq(ID_NUMBER)) has_number = true else if (m.eq(ID_BOOLEAN)) has_boolean = true else if (m.eq(ID_BIGINT)) has_bigint = true;
            }
            if (has_string or has_number or has_boolean or has_bigint) {
                var w: usize = 0;
                for (buf.items) |m| {
                    const drop = switch (self.get(m).kind) {
                        .string_literal => has_string,
                        .number_literal => has_number,
                        .boolean_literal => has_boolean,
                        .bigint_literal => has_bigint,
                        else => false,
                    };
                    if (!drop) {
                        buf.items[w] = m;
                        w += 1;
                    }
                }
                buf.shrinkRetainingCapacity(w);
            }
        }
        if (buf.items.len == 0) return ID_NEVER;
        if (buf.items.len == 1) return buf.items[0];
        // any-in-union collapses to any (TS semantics).
        for (buf.items) |m| if (isAny(self, m)) return ID_ANY;
        // Subtype reduction: drop any member that is a strict subtype of a
        // distinct member (TS keeps the widest type — e.g. `number[] | never[]`
        // → `number[]`).  Primitives/literals are already handled above and are
        // skipped here to avoid surprising collapses of nominal-ish types.
        if (buf.items.len > 1 and buf.items.len <= 32) {
            var w: usize = 0;
            outer: for (buf.items, 0..) |m, i| {
                if (subtypeReducible(self, m)) {
                    for (buf.items, 0..) |other, j| {
                        if (i == j or !subtypeReducible(self, other)) continue;
                        if (!isAssignableTo(self, m, other)) continue;
                        // `m <: other`.  If also `other <: m` they are
                        // equivalent — keep only the earlier index.
                        if (isAssignableTo(self, other, m)) {
                            if (j < i) continue :outer;
                        } else {
                            continue :outer; // strict subtype → drop m
                        }
                    }
                }
                buf.items[w] = m;
                w += 1;
            }
            buf.shrinkRetainingCapacity(w);
            if (buf.items.len == 1) return buf.items[0];
        }
        const list = try self.appendTypeIds(buf.items);
        return try self.add(.{ .kind = .union_t, .list_data = list });
    }

    pub fn arrayOf(self: *TypeStore, elem: TypeId) !TypeId {
        const list = try self.appendTypeIds(&.{elem});
        return try self.add(.{ .kind = .array_t, .list_data = list });
    }

    pub fn readonlyArrayOf(self: *TypeStore, elem: TypeId) !TypeId {
        const list = try self.appendTypeIds(&.{elem});
        return try self.add(.{ .kind = .readonly_array_t, .list_data = list });
    }

    pub fn restOf(self: *TypeStore, inner: TypeId) !TypeId {
        const list = try self.appendTypeIds(&.{inner});
        return try self.add(.{ .kind = .rest_t, .list_data = list });
    }

    pub fn tupleShape(self: *const TypeStore, tuple: *const Type) TupleShape {
        const elems = self.idsOf(tuple.list_data);
        var rest: ?TypeId = null;
        if (elems.len > 0 and self.get(elems[elems.len - 1]).kind == .rest_t) {
            rest = elems[elems.len - 1];
            const inner = self.idsOf(self.get(rest.?).list_data);
            if (inner.len > 0) {
                const t = self.get(inner[0]);
                const is_array = t.kind == .array_t or t.kind == .readonly_array_t;
                rest = if (is_array and t.list_data.len() > 0) self.idsOf(t.list_data)[0] else inner[0];
            }
        }
        const fixed = elems[0 .. elems.len - @intFromBool(rest != null)];
        return .{ .fixed = fixed, .required = fixed.len - @min(fixed.len, tuple.optional_elems), .rest = rest };
    }

    pub fn tupleOf(self: *TypeStore, elems: []const TypeId) !TypeId {
        const list = try self.appendTypeIds(elems);
        return try self.add(.{ .kind = .tuple_t, .list_data = list });
    }

    pub fn intersectionOf(self: *TypeStore, members: []const TypeId) !TypeId {
        // Flatten + dedup, mirroring unionOf.
        var buf = std.ArrayList(TypeId).empty;
        defer buf.deinit(self.gpa);
        for (members) |m| {
            const t = self.get(m);
            if (t.kind == .intersection_t) {
                for (self.idsOf(t.list_data)) |inner| {
                    try addUnique(self.gpa, &buf, inner);
                }
            } else {
                try addUnique(self.gpa, &buf, m);
            }
        }
        // `any` / `error` / `never` absorb within an intersection (TS: `any & T`
        // = `any`, `never & T` = `never`; the error type behaves as `any`).
        // Without this, `Enum1.A & string` (where the undefined `Enum1.A` is the
        // error/any type) stays `[any, string]` and reads as string-like — a
        // no-unnecessary-template-expression false positive.
        for (buf.items) |m| if (self.get(m).kind == .never) return ID_NEVER;
        for (buf.items) |m| {
            const k = self.get(m).kind;
            if (k == .any or k == .error_t) return m;
        }
        // A literal subsumes its primitive within an intersection: `string & "x"`
        // is just `"x"`.  Drop the plain primitive when a literal of the same
        // family is present, so the truthy literal isn't masked by a (possibly
        // falsy) primitive (no-unnecessary-condition's isPossiblyFalsy).
        var has_str_lit = false;
        var has_num_lit = false;
        var has_bool_lit = false;
        var has_bigint_lit = false;
        for (buf.items) |m| switch (self.get(m).kind) {
            .string_literal => has_str_lit = true,
            .number_literal => has_num_lit = true,
            .boolean_literal => has_bool_lit = true,
            .bigint_literal => has_bigint_lit = true,
            else => {},
        };
        if (has_str_lit or has_num_lit or has_bool_lit or has_bigint_lit) {
            var w: usize = 0;
            for (buf.items) |m| {
                const drop = switch (self.get(m).kind) {
                    .string => has_str_lit,
                    .number => has_num_lit,
                    .boolean => has_bool_lit,
                    .bigint => has_bigint_lit,
                    else => false,
                };
                if (!drop) {
                    buf.items[w] = m;
                    w += 1;
                }
            }
            buf.items.len = w;
        }
        // Incompatible primitive families have no inhabitants (`string & number`,
        // `"x" & 123`) → never.  Checked after flatten so a nested intersection's
        // primitive is seen against a sibling literal.
        var fam_str = false;
        var fam_num = false;
        var fam_bool = false;
        var fam_bigint = false;
        for (buf.items) |m| switch (self.get(m).kind) {
            .string, .string_literal => fam_str = true,
            .number, .number_literal => fam_num = true,
            .boolean, .boolean_literal => fam_bool = true,
            .bigint, .bigint_literal => fam_bigint = true,
            else => {},
        };
        var fam_count: u32 = 0;
        if (fam_str) fam_count += 1;
        if (fam_num) fam_count += 1;
        if (fam_bool) fam_count += 1;
        if (fam_bigint) fam_count += 1;
        if (fam_count >= 2) return ID_NEVER;
        // Two DIFFERENT literal values of the SAME family also have no
        // inhabitants (`"foo" & "bar"`, `1 & 2`) — a value can't equal two
        // distinct literals at once. The family check above only catches
        // CROSS-family clashes (`string & number`), not this same-family case.
        for (buf.items, 0..) |a, ai| {
            const ta = self.get(a);
            if (!isLiteralKind(ta.kind)) continue;
            for (buf.items[ai + 1 ..]) |b| {
                const tb = self.get(b);
                if (tb.kind != ta.kind) continue;
                if (!literalEql(ta.literal_value, tb.literal_value)) return ID_NEVER;
            }
        }
        // Two object types sharing a property name with mutually-exclusive
        // literal/primitive types also have no inhabitants (`{ type: "a" } &
        // { type: "b" }` → never) — the common discriminated-union pattern.
        // Checked shallowly (the property's OWN kind only, not recursing
        // into further-nested objects) to stay simple and avoid any risk of
        // infinite recursion through a self-referential structure.
        for (buf.items, 0..) |a, ai| {
            if (self.get(a).kind != .object_t) continue;
            for (buf.items[ai + 1 ..]) |b| {
                if (self.get(b).kind != .object_t) continue;
                if (self.objectPropsHaveExclusiveOverlap(self.get(a).object_props, self.get(b).object_props)) return ID_NEVER;
            }
        }
        if (buf.items.len == 0) return ID_NEVER;
        if (buf.items.len == 1) return buf.items[0];
        const list = try self.appendTypeIds(buf.items);
        return try self.add(.{ .kind = .intersection_t, .list_data = list });
    }

    fn isLiteralKind(k: TypeKind) bool {
        return switch (k) {
            .string_literal, .number_literal, .boolean_literal, .bigint_literal => true,
            else => false,
        };
    }

    /// True when `a`/`b` (two objects' own property lists) share a property
    /// name whose value types are BOTH literal (unit) types and mutually
    /// exclusive: different literal families (`"x"` vs `1`) or the same
    /// family with two different values (`"x"` vs `"y"`). This mirrors
    /// tsc's actual discriminated-union reduction, which is specifically a
    /// literal/discriminant heuristic — NOT a general "any two incompatible
    /// property types make the whole object never" rule: `{ prop: string }
    /// & { prop: number }` stays a live (if never-inhabited) intersection
    /// type in tsc's own output (verified: intersectionTypeInference2.ts),
    /// it does NOT collapse to bare `never` the way `{ kind: "a" } & {
    /// kind: "b" }` does. Requiring BOTH sides to be literal (not just
    /// "some primitive family") is what keeps that distinction.
    fn objectPropsHaveExclusiveOverlap(self: *const TypeStore, a: ObjectPropList, b: ObjectPropList) bool {
        for (self.propsOf(a)) |pa| {
            const pb = findProp(self.propsOf(b), pa.name) orelse continue;
            const ta = self.get(pa.type_id);
            const tb = self.get(pb.type_id);
            // Both already guarded to a literal kind below, so "different
            // family" and "different kind" coincide — no separate family
            // classification needed (two distinct literal kinds are never
            // the same family, and two of the same kind always are).
            if (!isLiteralKind(ta.kind) or !isLiteralKind(tb.kind)) continue;
            if (ta.kind != tb.kind) return true;
            if (!literalEql(ta.literal_value, tb.literal_value)) return true;
        }
        return false;
    }

    pub fn objectOf(self: *TypeStore, props: []const ObjectProp) !TypeId {
        if (props.len == 0) return try self.add(.{ .kind = .object_t });
        // Append props to the object prop pool.
        const start: u32 = @intCast(self.object_prop_pool.items.len);
        try self.object_prop_pool.appendSlice(self.gpa, props);
        const end: u32 = @intCast(self.object_prop_pool.items.len);
        return try self.add(.{
            .kind = .object_t,
            .object_props = .{ .start = start, .end = end },
        });
    }

    pub fn typeRef(self: *TypeStore, name: []const u8, args: []const TypeId) !TypeId {
        const list = if (args.len == 0) TypeIdList.empty else try self.appendTypeIds(args);
        return try self.add(.{ .kind = .type_ref, .name = name, .list_data = list });
    }

    /// A `type_ref` tagged with the declaring `symbol_scope` of its named symbol
    /// (for the context-aware printer). `symbol_scope` must outlive the store
    /// (interned by the checker).
    pub fn typeRefScoped(self: *TypeStore, name: []const u8, args: []const TypeId, symbol_scope: []const u8) !TypeId {
        const list = if (args.len == 0) TypeIdList.empty else try self.appendTypeIds(args);
        return try self.add(.{ .kind = .type_ref, .name = name, .list_data = list, .symbol_scope = symbol_scope });
    }

    /// A type-parameter type carrying its constraint (in `list_data[0]`, empty
    /// when unconstrained). `name` is the parameter name (`T`). Distinct from a
    /// `type_ref` so the facade's isTypeParameter / getConstraint work and
    /// assignability can treat `concrete → type_param` as not-assignable.
    pub fn typeParam(self: *TypeStore, name: []const u8, constraint: TypeId) !TypeId {
        return self.typeParamOwned(name, constraint, 0);
    }

    /// A type parameter tagged with the declaration that introduced it.
    pub fn typeParamOwned(self: *TypeStore, name: []const u8, constraint: TypeId, owner: u32) !TypeId {
        const list = if (constraint == .none) TypeIdList.empty else try self.appendTypeIds(&.{constraint});
        return try self.add(.{ .kind = .type_param, .name = name, .list_data = list, .tp_owner = owner });
    }

    fn addUnique(gpa: std.mem.Allocator, buf: *std.ArrayList(TypeId), id: TypeId) !void {
        for (buf.items) |x| if (x.eq(id)) return;
        try buf.append(gpa, id);
    }

    /// Union dedup that ignores `tp_owner`.  TypeScript is STRUCTURAL:
    /// `<T>(x: T) => T[]` declared twice is ONE type, however the two `T`s are
    /// tracked internally.  Parameter identity is inference bookkeeping and must
    /// not leak into a type's observable shape — without this, `[f, g]` of two
    /// such functions prints as a two-member union.
    fn addUniqueStructural(self: *TypeStore, buf: *std.ArrayList(TypeId), id: TypeId) !void {
        for (buf.items) |*x| {
            if (x.eq(id)) return;
            if (self.eqlIgnoringOwner(x.*, id, 0)) {
                // Twins that differ only in an `any`'s display tag (a module
                // object shown as `typeof import("…")`) merge to the plain-any
                // spelling, whichever order they arrive in — the tag is
                // display-only and must not change the union's shape.
                if (self.containsTaggedAny(x.*, 0) and !self.containsTaggedAny(id, 0)) x.* = id;
                return;
            }
        }
        try buf.append(self.gpa, id);
    }

    /// True when an `any` carrying a display tag (see `eqlIgnoringOwner`) is
    /// reachable from `id` through the same children that comparison walks.
    fn containsTaggedAny(self: *const TypeStore, id: TypeId, depth: u8) bool {
        if (depth > 6 or id.eq(TypeId.none)) return false;
        const t = &self.types.items[id.toInt()];
        if (t.kind == .any) return t.display_name.len > 0;
        for (self.idsOf(t.alias_args)) |c| if (self.containsTaggedAny(c, depth + 1)) return true;
        for (self.idsOf(t.list_data)) |c| if (self.containsTaggedAny(c, depth + 1)) return true;
        for (self.propsOf(t.object_props)) |p| {
            if (self.containsTaggedAny(p.type_id, depth + 1)) return true;
            if (p.has_write_type and self.containsTaggedAny(p.write_type_id, depth + 1)) return true;
        }
        for (self.signaturesOf(t.signatures)) |s| {
            if (self.containsTaggedAny(s.return_type, depth + 1)) return true;
            if (self.containsTaggedAny(s.predicate_target, depth + 1)) return true;
            for (self.signatureParamsOf(s)) |c| if (self.containsTaggedAny(c, depth + 1)) return true;
        }
        return false;
    }

    /// Mirrors the intern `eql` field-for-field, except that a `.type_param`'s
    /// `tp_owner` is ignored and children are compared RECURSIVELY (the intern
    /// comparison can use id equality because children are already interned).
    /// Every field the intern check looks at must be checked here too — leaving
    /// one out silently merges types tsc keeps apart (predicate targets and
    /// index-signature metadata each cost rows before they were added).
    fn eqlIgnoringOwner(self: *const TypeStore, a: TypeId, b: TypeId, depth: u8) bool {
        if (a.eq(b)) return true;
        if (depth > 6) return false;
        const ta = &self.types.items[a.toInt()];
        const tb = &self.types.items[b.toInt()];
        if (ta.kind != tb.kind) return false;
        if (!literalEql(ta.literal_value, tb.literal_value)) return false;
        if (!std.mem.eql(u8, ta.name, tb.name)) return false;
        if (!std.mem.eql(u8, ta.alias_name, tb.alias_name)) return false;
        // An `any`'s display tag (a module object rendered `typeof
        // import("…")`) is display-only: it stays in intern identity so the
        // tagged type keeps its own slot, but composites that differ only in
        // it are the same type for union dedup.
        if (ta.kind != .any and !std.mem.eql(u8, ta.display_name, tb.display_name)) return false;
        if (!std.mem.eql(u8, ta.symbol_scope, tb.symbol_scope)) return false;
        if (!std.mem.eql(u8, ta.enum_name, tb.enum_name)) return false;
        if (ta.is_overload_set != tb.is_overload_set) return false;
        if (ta.optional_elems != tb.optional_elems) return false;
        {
            const aa = self.idsOf(ta.alias_args);
            const ba = self.idsOf(tb.alias_args);
            if (aa.len != ba.len) return false;
            for (aa, ba) |x, y| {
                if (!self.eqlIgnoringOwner(x, y, depth + 1)) return false;
            }
        }
        const la = self.idsOf(ta.list_data);
        const lb = self.idsOf(tb.list_data);
        if (la.len != lb.len) return false;
        for (la, lb) |x, y| {
            if (!self.eqlIgnoringOwner(x, y, depth + 1)) return false;
        }
        const pa = self.propsOf(ta.object_props);
        const pb = self.propsOf(tb.object_props);
        if (pa.len != pb.len) return false;
        for (pa, pb) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name)) return false;
            if (!self.eqlIgnoringOwner(x.type_id, y.type_id, depth + 1)) return false;
            if (x.optional != y.optional or x.readonly != y.readonly or
                x.is_method != y.is_method or x.is_fn_property != y.is_fn_property or
                x.is_static != y.is_static) return false;
            if (!std.mem.eql(u8, x.index_key_name, y.index_key_name)) return false;
            if (x.index_key_is_number != y.index_key_is_number) return false;
            if (x.index_key_is_pattern != y.index_key_is_pattern) return false;
            if (x.key_single_quoted != y.key_single_quoted) return false;
            if (x.has_write_type != y.has_write_type) return false;
            if (x.has_write_type and !self.eqlIgnoringOwner(x.write_type_id, y.write_type_id, depth + 1)) return false;
            if (x.is_getter_only != y.is_getter_only) return false;
        }
        const sa = self.signaturesOf(ta.signatures);
        const sb = self.signaturesOf(tb.signatures);
        if (sa.len != sb.len) return false;
        for (sa, sb) |x, y| {
            if (!self.eqlIgnoringOwner(x.return_type, y.return_type, depth + 1)) return false;
            if (x.is_async != y.is_async or x.is_generator != y.is_generator or
                x.is_assertion != y.is_assertion or x.is_construct != y.is_construct) return false;
            if (x.rest_param_index != y.rest_param_index) return false;
            if (x.predicate_param_index != y.predicate_param_index) return false;
            if (!self.eqlIgnoringOwner(x.predicate_target, y.predicate_target, depth + 1)) return false;
            if (x.type_param_fp != y.type_param_fp) return false;
            const xpa = self.signatureParamsOf(x);
            const ypa = self.signatureParamsOf(y);
            if (xpa.len != ypa.len) return false;
            for (xpa, ypa) |m, nn| {
                if (!self.eqlIgnoringOwner(m, nn, depth + 1)) return false;
            }
            const xoa = self.signatureParamOptionalsOf(x);
            const yoa = self.signatureParamOptionalsOf(y);
            if (xoa.len != yoa.len) return false;
            for (xoa, yoa) |m, nn| if (m != nn) return false;
            const xna = self.signatureParamNamesOf(x);
            const yna = self.signatureParamNamesOf(y);
            if (xna.len != yna.len) return false;
            for (xna, yna) |m, nn| if (!std.mem.eql(u8, m, nn)) return false;
        }
        return true;
    }
};

// ── Assignability ────────────────────────────────────────────

/// The elements of a tuple: the leading `required` of `fixed` must be present,
/// and any number of `rest` may follow.
pub const TupleShape = struct {
    fixed: []const TypeId,
    required: usize,
    rest: ?TypeId,

    /// The type at position `i`, or null past the end.
    pub fn at(self: TupleShape, i: usize) ?TypeId {
        return if (i < self.fixed.len) self.fixed[i] else self.rest;
    }

    /// Whether every length `self` can have is a length `target` can have.
    pub fn fitsIn(self: TupleShape, target: TupleShape) bool {
        if (self.required < target.required) return false;
        return target.rest != null or (self.rest == null and self.fixed.len <= target.fixed.len);
    }
};

/// `isAssignableTo` for an optional element, which also accepts `undefined`.
fn isAssignableToOptional(store: *const TypeStore, source: TypeId, target: TypeId) bool {
    const s = store.get(source);
    if (s.kind == .undefined_t) return true;
    if (s.kind != .union_t) return isAssignableTo(store, source, target);
    for (store.idsOf(s.list_data)) |m| if (!isAssignableToOptional(store, m, target)) return false;
    return true;
}

/// Is `source` assignable to `target`?  Approximates TS's `isAssignableTo`
/// to the depth needed for the type-aware rule family.
pub fn isAssignableTo(store: *const TypeStore, source: TypeId, target: TypeId) bool {
    if (source.eq(target)) return true;
    if (isUnknown(store, target)) return true;
    if (isAny(store, source) or isAny(store, target)) return true;
    const s = store.get(source);
    if (s.kind == .never) return true;
    // Union source: every member must be assignable to target.
    if (s.kind == .union_t) {
        for (store.idsOf(s.list_data)) |m| {
            if (!isAssignableTo(store, m, target)) return false;
        }
        return true;
    }
    // Union target: source assignable to ANY member.
    const t = store.get(target);
    if (t.kind == .union_t) {
        for (store.idsOf(t.list_data)) |m| {
            if (isAssignableTo(store, source, m)) return true;
        }
        return false;
    }
    // Intersection target: source must be assignable to EVERY member.
    if (t.kind == .intersection_t) {
        for (store.idsOf(t.list_data)) |m| {
            if (!isAssignableTo(store, source, m)) return false;
        }
        return true;
    }
    // Intersection source: ANY member assignable to target is enough.
    if (s.kind == .intersection_t) {
        for (store.idsOf(s.list_data)) |m| {
            if (isAssignableTo(store, m, target)) return true;
        }
        return false;
    }
    // Literal → primitive of same kind.
    if (s.kind == .string_literal and t.kind == .string) return true;
    if (s.kind == .number_literal and t.kind == .number) return true;
    if (s.kind == .boolean_literal and t.kind == .boolean) return true;
    if (s.kind == .bigint_literal and t.kind == .bigint) return true;
    // Literal → same-value literal of the same kind.
    if (s.kind == .string_literal and t.kind == .string_literal) {
        return std.mem.eql(u8, s.literal_value.string, t.literal_value.string);
    }
    if (s.kind == .number_literal and t.kind == .number_literal) {
        return s.literal_value.number == t.literal_value.number;
    }
    if (s.kind == .boolean_literal and t.kind == .boolean_literal) {
        return s.literal_value.boolean == t.literal_value.boolean;
    }
    if (s.kind == .bigint_literal and t.kind == .bigint_literal) {
        return std.mem.eql(u8, s.literal_value.bigint, t.literal_value.bigint);
    }
    // Structural object: target's every prop present + assignable in source.
    if (s.kind == .object_t and t.kind == .object_t) {
        const s_props = store.propsOf(s.object_props);
        for (store.propsOf(t.object_props)) |tp| {
            const sp = findProp(s_props, tp.name) orelse {
                // Missing prop: only ok if the target prop is optional.
                if (tp.optional) continue;
                return false;
            };
            // Optional source + required target: source may not have a value.
            if (sp.optional and !tp.optional) return false;
            if (!isAssignableTo(store, sp.type_id, tp.type_id)) return false;
        }
        return true;
    }
    // Array/tuple covariance (sound for read-only positions).
    if ((s.kind == .array_t or s.kind == .readonly_array_t) and
        (t.kind == .array_t or t.kind == .readonly_array_t))
    {
        // `readonly T[]` is NOT assignable to `T[]` (the mutable form
        // permits writes the readonly type forbids).
        if (s.kind == .readonly_array_t and t.kind == .array_t) return false;
        const se = store.idsOf(s.list_data);
        const te = store.idsOf(t.list_data);
        if (se.len == 0 or te.len == 0) return false;
        return isAssignableTo(store, se[0], te[0]);
    }
    // Tuple ↔ tuple: element-wise covariant.
    if (s.kind == .tuple_t and t.kind == .tuple_t) {
        const from = store.tupleShape(s);
        const to = store.tupleShape(t);
        if (!from.fitsIn(to)) return false;
        for (0..@max(from.fixed.len, to.fixed.len) + 1) |i| {
            const a = from.at(i) orelse continue;
            const b = to.at(i) orelse continue;
            const optional = i < to.fixed.len and i >= to.required;
            if (!(if (optional) isAssignableToOptional(store, a, b) else isAssignableTo(store, a, b))) return false;
        }
        return true;
    }
    // Tuple → array: tuple T1, T2, ... assignable to (T1 | T2 | ...)[].
    if (s.kind == .tuple_t and (t.kind == .array_t or t.kind == .readonly_array_t)) {
        const elems = store.idsOf(s.list_data);
        const te = store.idsOf(t.list_data);
        if (te.len == 0) return false;
        for (elems) |e| if (!isAssignableTo(store, e, te[0])) return false;
        return true;
    }
    // type_ref: same NAME and assignable type args (covariant approximation).
    if (s.kind == .type_ref and t.kind == .type_ref) {
        if (!std.mem.eql(u8, s.name, t.name)) return false;
        const sa = store.idsOf(s.list_data);
        const ta = store.idsOf(t.list_data);
        if (sa.len != ta.len) return false;
        for (sa, ta) |a, b| if (!isAssignableTo(store, a, b)) return false;
        return true;
    }
    // Function variance:
    //   - target's param count <= source's param count (extra source
    //     params are allowed — JS callers can ignore).
    //   - parameters contravariant: target_param assignable to source_param.
    //   - return covariant: source_return assignable to target_return.
    if (s.kind == .function_t and t.kind == .function_t) {
        const s_sigs = store.signaturesOf(s.signatures);
        const t_sigs = store.signaturesOf(t.signatures);
        if (s_sigs.len == 0 or t_sigs.len == 0) return false;
        // Use the first overload of each — TSe rule family doesn't
        // exercise overload matrix selection.
        const ss = s_sigs[0];
        const ts = t_sigs[0];
        const s_params = store.signatureParamsOf(ss);
        const t_params = store.signatureParamsOf(ts);
        if (t_params.len > s_params.len) return false;
        for (t_params, 0..) |tp, i| {
            // contravariant: target_param ≤ source_param.
            if (!isAssignableTo(store, tp, s_params[i])) return false;
        }
        return isAssignableTo(store, ss.return_type, ts.return_type);
    }
    return false;
}

pub fn findProp(props: []const ObjectProp, name: []const u8) ?ObjectProp {
    for (props) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

// ── Anyness — the core query for no-unsafe-* rules ──────────

/// Returns true when the type is `any` or contains `any` anywhere reachable
/// without a barrier (function return type counts; opaque type ref payload
/// does not — we don't follow refs here).
pub fn isAny(store: *const TypeStore, id: TypeId) bool {
    if (id.eq(ID_ANY)) return true;
    const t = store.get(id);
    return t.kind == .any;
}

/// True when the type is `unknown` or contains `unknown` reachable at
/// any composite position.  `unknown` is the recommended safe target
/// for any-typed values (e.g. `function f(x: unknown)` is the typed
/// API contract that says "I'll narrow this before use"), so the
/// unsafe-* rules must suppress when the destination type accepts
/// any via an unknown slot.
pub fn isUnknown(store: *const TypeStore, id: TypeId) bool {
    if (id.eq(ID_UNKNOWN)) return true;
    return store.get(id).kind == .unknown;
}

/// True when the type is the built-in `Function` type — typescript-eslint
/// flags calling values of type `Function` because the type is callable
/// without signature constraints (any args, any return).  This catches
/// the simple case (`const f: Function = ...; f()`) but not custom
/// subtypes (`interface MyFn extends Function {}`) which would need
/// interface heritage tracking we don't yet do.
pub fn isFunctionRef(store: *const TypeStore, id: TypeId) bool {
    const t = store.get(id);
    if (t.kind != .type_ref) return false;
    return std.mem.eql(u8, t.name, "Function");
}

/// True when the type is the "error" type — unresolved type-name
/// reference.  TSe's rules fire `error*` messageIds on these.
pub fn isError(store: *const TypeStore, id: TypeId) bool {
    if (id.eq(ID_ERROR)) return true;
    return store.get(id).kind == .error_t;
}

/// True when the type is `Promise<T>` (any T or T contains any).
pub fn isPromiseOfAny(store: *const TypeStore, id: TypeId) bool {
    const t = store.get(id);
    if (t.kind != .type_ref) return false;
    if (!std.mem.eql(u8, t.name, "Promise")) return false;
    const args = store.idsOf(t.list_data);
    if (args.len == 0) return false;
    return containsAny(store, args[0]);
}

/// True when the type is a `Promise<…>` reference (any type args, or none).
/// Looser than isPromiseOfAny — used to recognise a Promise receiver for
/// contextual typing of `.then`/`.catch` rejection callbacks.
pub fn isPromiseRef(store: *const TypeStore, id: TypeId) bool {
    const t = store.get(id);
    return t.kind == .type_ref and std.mem.eql(u8, t.name, "Promise");
}

/// True when the type is `any[]` / `readonly any[]` / `Array<any>` /
/// `ReadonlyArray<any>` — TSe's "any array" classification.
pub fn isAnyArray(store: *const TypeStore, id: TypeId) bool {
    const t = store.get(id);
    switch (t.kind) {
        .array_t, .readonly_array_t => {
            const elems = store.idsOf(t.list_data);
            return elems.len > 0 and containsAny(store, elems[0]);
        },
        .type_ref => {
            if (std.mem.eql(u8, t.name, "Array") or std.mem.eql(u8, t.name, "ReadonlyArray")) {
                const args = store.idsOf(t.list_data);
                return args.len > 0 and containsAny(store, args[0]);
            }
            return false;
        },
        else => return false,
    }
}

/// The declared constraint of a generic type parameter: `T extends string`
/// → the `string` TypeId.  Returns null for an unconstrained parameter
/// (`<T>`) or any non-`type_param` type.  The constraint is stored as the
/// sole element of the `type_param` entry's `list_data` (see
/// `TypeStore.typeParam`).
pub fn typeParamConstraint(store: *const TypeStore, id: TypeId) ?TypeId {
    const t = store.get(id);
    if (t.kind != .type_param) return null;
    const ids = store.idsOf(t.list_data);
    if (ids.len == 0) return null;
    return ids[0];
}

/// The "apparent type" whose KIND should drive type-aware rule dispatch.
/// A constrained type parameter presents as its constraint, transitively
/// (`U extends T`, `T extends string` → `string`); an unconstrained
/// parameter and every non-`type_param` type are returned unchanged.
///
/// Centralises the `T extends C` → `C` resolution so callers
/// (`typeIdKind`, the strict-boolean / no-unnecessary-condition rules, …)
/// classify a constrained parameter by its constraint instead of treating
/// it as `any`.  A cycle guard bounds pathological self-referential chains.
pub fn apparentType(store: *const TypeStore, id: TypeId) TypeId {
    var cur = id;
    var guard: u8 = 0;
    while (guard < 16) : (guard += 1) {
        const c = typeParamConstraint(store, cur) orelse return cur;
        if (c.eq(cur)) return cur;
        cur = c;
    }
    return cur;
}

pub fn containsUnknown(store: *const TypeStore, id: TypeId) bool {
    if (isUnknown(store, id)) return true;
    const t = store.get(id);
    return switch (t.kind) {
        .union_t, .intersection_t => for (store.idsOf(t.list_data)) |m| {
            if (containsUnknown(store, m)) break true;
        } else false,
        .array_t, .readonly_array_t, .tuple_t => for (store.idsOf(t.list_data)) |m| {
            if (containsUnknown(store, m)) break true;
        } else false,
        // type_ref with type args: peek args.  Catches Set<unknown>,
        // Promise<unknown>, etc.
        .type_ref => for (store.idsOf(t.list_data)) |m| {
            if (containsUnknown(store, m)) break true;
        } else false,
        else => false,
    };
}

/// True when the type has any `any` reachable in the local shape: unions
/// where one member is any, intersections (any & T = any), generics whose
/// type arguments contain any (`Promise<any>`, `Set<any>`).  Used by
/// no-unsafe-assignment to flag `const x: { a: number } = { a: anyVal }`
/// when the source has any in the corresponding slot.
pub fn containsAny(store: *const TypeStore, id: TypeId) bool {
    if (isAny(store, id)) return true;
    const t = store.get(id);
    return switch (t.kind) {
        .union_t, .intersection_t => for (store.idsOf(t.list_data)) |m| {
            if (containsAny(store, m)) break true;
        } else false,
        .array_t, .readonly_array_t, .tuple_t => for (store.idsOf(t.list_data)) |m| {
            if (containsAny(store, m)) break true;
        } else false,
        // Walk generic type args: `Promise<any>`, `Set<any>`, etc.
        .type_ref => for (store.idsOf(t.list_data)) |m| {
            if (containsAny(store, m)) break true;
        } else false,
        // Walk object properties: `{ a: any }` should report anyness.
        .object_t => for (store.propsOf(t.object_props)) |p| {
            if (containsAny(store, p.type_id)) break true;
        } else false,
        else => false,
    };
}

/// True when the type reaches `error` at any composite position.  TSe's
/// unsafe-* rules fire `error*` messageIds on these — an unresolved
/// type name reads as `error typed` in the diagnostic data.
pub fn containsError(store: *const TypeStore, id: TypeId) bool {
    if (isError(store, id)) return true;
    const t = store.get(id);
    return switch (t.kind) {
        .union_t, .intersection_t, .array_t, .readonly_array_t, .tuple_t, .type_ref => for (store.idsOf(t.list_data)) |m| {
            if (containsError(store, m)) break true;
        } else false,
        .object_t => for (store.propsOf(t.object_props)) |p| {
            if (containsError(store, p.type_id)) break true;
        } else false,
        else => false,
    };
}

test "TypeStore singletons" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();
    try std.testing.expect(isAny(&store, ID_ANY));
    try std.testing.expect(!isAny(&store, ID_NUMBER));
    try std.testing.expect(!containsAny(&store, ID_STRING));
}

test "cloneTypeInto deep-copies across stores" {
    // TypeStores are arena-backed in production (names/literals duped into the
    // arena are freed with it), so model that here.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    var a = try TypeStore.init(al);
    var b = try TypeStore.init(al);

    // In store A: a named object `{ x: number; tag: "go" }` plus an array of it.
    const lit = try a.stringLiteral("go");
    const props = [_]ObjectProp{
        .{ .name = "x", .type_id = ID_NUMBER },
        .{ .name = "tag", .type_id = lit },
    };
    const obj = try a.add(.{ .kind = .object_t, .object_props = try a.appendObjectProps(&props), .name = "Foo" });
    const arr = try a.arrayOf(obj);

    // Clone the array into store B.
    const cloned = try b.cloneTypeInto(&a, arr, 0);

    // Structure survives: array → object "Foo" with x:number and tag:"go".
    const ct = b.get(cloned);
    try std.testing.expectEqual(TypeKind.array_t, ct.kind);
    const elem_ids = b.idsOf(ct.list_data);
    try std.testing.expectEqual(@as(usize, 1), elem_ids.len);
    const co = b.get(elem_ids[0]);
    try std.testing.expectEqual(TypeKind.object_t, co.kind);
    try std.testing.expectEqualStrings("Foo", co.name);
    const cprops = b.propsOf(co.object_props);
    try std.testing.expectEqual(@as(usize, 2), cprops.len);
    try std.testing.expectEqualStrings("x", cprops[0].name);
    try std.testing.expect(cprops[0].type_id.eq(ID_NUMBER));
    try std.testing.expectEqualStrings("tag", cprops[1].name);
    const tagv = b.get(cprops[1].type_id);
    try std.testing.expectEqual(TypeKind.string_literal, tagv.kind);
    try std.testing.expectEqualStrings("go", tagv.literal_value.string);

    // A tuple keeps its optional elements.
    const list = try a.appendTypeIds(&.{ID_NUMBER});
    const tuple = try a.add(.{ .kind = .tuple_t, .list_data = list, .optional_elems = 1 });
    try std.testing.expectEqual(@as(u32, 1), b.get(try b.cloneTypeInto(&a, tuple, 0)).optional_elems);

    // The clone is independent: store A can be mutated/freed without affecting B.
    // (names were duped into B's allocator.)
}

test "TypeStore union flattens and collapses any" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();
    const num_or_str = try store.unionOf(&.{ ID_NUMBER, ID_STRING });
    try std.testing.expect(!containsAny(&store, num_or_str));
    const with_any = try store.unionOf(&.{ ID_NUMBER, ID_ANY });
    try std.testing.expect(with_any.eq(ID_ANY));
}

test "tuple assignability: only optional elements may be absent" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();
    const empty = try store.tupleOf(&.{});
    const one = try store.tupleOf(&.{ID_NUMBER});
    const list = try store.appendTypeIds(&.{ID_NUMBER});
    const optional = try store.add(.{ .kind = .tuple_t, .list_data = list, .optional_elems = 1 });
    try std.testing.expect(!one.eq(optional));
    try std.testing.expect(isAssignableTo(&store, empty, optional));
    try std.testing.expect(isAssignableTo(&store, one, optional));
    try std.testing.expect(!isAssignableTo(&store, optional, one));
    try std.testing.expect(!isAssignableTo(&store, empty, one));
    try std.testing.expect(!isAssignableTo(&store, one, empty));
}

test "TypeStore array of any flagged by containsAny" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();
    const arr_any = try store.arrayOf(ID_ANY);
    try std.testing.expect(!isAny(&store, arr_any));
    try std.testing.expect(containsAny(&store, arr_any));
}

test "typeParamConstraint / apparentType resolve constrained type params" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();

    // `T extends string` → constraint is string; apparent type is string.
    const t_str = try store.typeParam("T", ID_STRING);
    try std.testing.expect(typeParamConstraint(&store, t_str).?.eq(ID_STRING));
    try std.testing.expect(apparentType(&store, t_str).eq(ID_STRING));

    // Unconstrained `T` → no constraint; apparent type is the param itself.
    const t_free = try store.typeParam("T", .none);
    try std.testing.expect(typeParamConstraint(&store, t_free) == null);
    try std.testing.expect(apparentType(&store, t_free).eq(t_free));

    // Transitive: `U extends T extends string` resolves through to string.
    const u_t = try store.typeParam("U", t_str);
    try std.testing.expect(apparentType(&store, u_t).eq(ID_STRING));

    // Non-type_param types pass through unchanged.
    try std.testing.expect(typeParamConstraint(&store, ID_NUMBER) == null);
    try std.testing.expect(apparentType(&store, ID_NUMBER).eq(ID_NUMBER));
}

test "TypeStore pointers and slices stay valid as the store grows" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();

    const ids = try store.appendTypeIds(&.{ ID_NUMBER, ID_STRING });
    const props = try store.appendObjectProps(&.{.{ .name = "a", .type_id = ID_NUMBER }});
    const params = try store.appendSignatureParamsFull(&.{ID_STRING}, &.{"x"}, &.{true});
    const sigs = try store.appendSignatures(&.{.{ .params_start = params.start, .params_end = params.end, .return_type = ID_VOID }});
    const obj = try store.add(.{ .kind = .object_t, .list_data = ids, .object_props = props, .signatures = sigs });

    const t = store.get(obj);
    const held_ids = store.idsOf(ids);
    const held_props = store.propsOf(props);
    const held_sigs = store.signaturesOf(sigs);
    const held_params = store.signatureParamsOf(held_sigs[0]);
    const held_names = store.signatureParamNamesOf(held_sigs[0]);
    const held_optionals = store.signatureParamOptionalsOf(held_sigs[0]);

    // Large enough that every list outgrows its buffer many times.
    for (0..20_000) |i| {
        _ = try store.numberLiteral(@floatFromInt(i));
        _ = try store.appendTypeIds(&.{ID_ANY});
        _ = try store.appendObjectProps(&.{.{ .name = "b", .type_id = ID_ANY }});
        const p = try store.appendSignatureParams(&.{ID_ANY}, &.{});
        _ = try store.appendSignatures(&.{.{ .params_start = p.start, .params_end = p.end, .return_type = ID_ANY }});
    }

    try std.testing.expectEqual(TypeKind.object_t, t.kind);
    try std.testing.expectEqualSlices(TypeId, &.{ ID_NUMBER, ID_STRING }, held_ids);
    try std.testing.expectEqualStrings("a", held_props[0].name);
    try std.testing.expect(held_sigs[0].return_type.eq(ID_VOID));
    try std.testing.expectEqualSlices(TypeId, &.{ID_STRING}, held_params);
    try std.testing.expectEqualStrings("x", held_names[0]);
    try std.testing.expect(held_optionals[0]);
}

test "TypeStore appends a slice of its own list across growth" {
    var store = try TypeStore.init(std.testing.allocator);
    defer store.deinit();

    // Each round doubles the list, so every append has to grow it.
    var list = try store.appendTypeIds(&.{ ID_NUMBER, ID_STRING });
    for (0..14) |_| {
        const start: u32 = @intCast(store.type_id_pool.items.len);
        _ = try store.appendTypeIds(store.idsOf(list));
        _ = try store.appendTypeIds(store.idsOf(list));
        list = .{ .start = start, .end = @intCast(store.type_id_pool.items.len) };
    }
    for (store.idsOf(list), 0..) |id, i|
        try std.testing.expect(id.eq(if (i % 2 == 0) ID_NUMBER else ID_STRING));
}
