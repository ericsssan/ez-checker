// Tuples, callback arity and spread arguments.
declare function on(k: "a", f: (x: { p: number }) => void): 1;
declare function on(k: "b", f: (x: { q: string }) => void): 2;
let i1 = on("b", ({ q, ...r }) => {}); //=> 2
declare function ar(f: (x: [string]) => void): 1;
declare function ar(f: (x: [number?]) => void, n: number): 2;
let i2 = ar(([b]) => {}, 1); //=> 2
let i3 = ar(([b, c = "s"]) => {}); //=> 1
declare function pr(f: (x: { p: number }, y: number) => void): 1;
declare function pr(f: (x: { q: string }) => void): 2;
let i4 = pr(({ a: { b = 1 } }) => {}); //=> 1
function s([a = 1]) {} //=> ([a]: [(number | undefined)?]) => void
declare function take<U>(f: (x: U) => void): U;
declare function ov(x: [number?]): "opt";
declare function ov(x: any): "other";
declare function ro(x: readonly [number?]): "opt";
declare function ro(x: any): "other";
declare function lab(x: [a?: number]): "opt";
declare function lab(x: any): "other";
declare const fixed: readonly [number?];
declare const p: Parameters<typeof s>[0];
let i5 = ov(take(s)); //=> "opt"
let i6 = ro(take(s)); //=> "opt"
let i7 = lab(p); //=> "opt"
let i8 = ov(fixed); //=> "other" //TODO
declare function f(x: { a: number }): 1;
declare function f(x: { a: any }): 2;
declare const v: { a: any };
let i9 = f(v); //=> 2 //TODO
declare function c(f: (x: string, y: number) => void): 1;
declare function c(f: any): 2;
declare const one: (x: string) => void;
declare const three: (x: string, y: number, z: number) => void;
declare const rest: (...a: any[]) => any;
declare const make: new () => object;
let i10 = c(one); //=> 1
let i11 = c(three); //=> 2 //TODO
let i12 = c(rest); //=> 2
let i13 = c(make); //=> 2
