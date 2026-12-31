// Binding patterns in callbacks, and implied tuples against optional ones.
declare function on(k: "a", f: (x: { p: number }) => void): 1;
declare function on(k: "b", f: (x: { q: string }) => void): 2;
let f1 = on("b", ({ q }) => q); //=> 2
let f2 = on("b", ({ q = "z" }) => {}); //=> 2
let f3 = on("b", function ({ q }) {}); //=> 2
declare function nn<T>(f: (...args: T[]) => void): T;
let f4 = nn(({ a }, [b = 1]) => {}); //=> unknown
declare function all<A extends any[]>(f: (...args: A) => void): A;
let f5 = all(([b = 1]) => {}); //=> [any]
declare function of<T>(f: (x: T) => string): T;
let f6 = of(({ a }) => ""); //=> unknown //TODO
function h([a, b = 1]) {} //=> ([a, b]: [any, (number | undefined)?]) => void
declare const t: Parameters<typeof h>[0];
declare function f0(x: [any, number?]): "opt";
declare function f0(x: unknown): "unk";
let f7 = f0(t); //=> "opt"
declare function same<F>(f: F): F;
let f8 = same(([b]) => {}); //=> ([b]: [any]) => void
declare function con<F extends (...a: any[]) => any>(f: F): F;
let f9 = con(({ q, ...r }) => {}); //=> ({ q, ...r }: any) => void
