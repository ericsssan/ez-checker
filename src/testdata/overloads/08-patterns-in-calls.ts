// Pattern types meeting calls.
function p1({ a = 1 }) {} //=> ({ a }: { a?: number | undefined; }) => void
function p2([a = 1, ...r]) {} //=> ([a, ...r]: [(number | undefined)?, ...any[]]) => void //TODO
function p3({ a: { b = 1 } = {} }) {} //=> ({ a: { b } }: { a?: { b?: number | undefined; } | undefined; }) => void
function p4([a, b = "s"]) {} //=> ([a, b]: [any, (string | undefined)?]) => void
declare function take<U>(f: (x: U) => void): U;
declare function elem<T>(x: T[]): T;
declare function call<A extends any[]>(f: (...a: A) => void): A;
declare function o1(x: { a?: number }): 1;
declare function o1(x: any): 0;
declare function o2(f: (x: { a?: number }) => void): 1;
declare function o2(f: any): 0;
declare function o3(f: (x: {}) => void): 1;
declare function o3(f: any): 0;
declare function o4(x: number[]): 1;
declare function o4(x: any): 0;
declare function o5(x: [number?]): 1;
declare function o5(x: any): 0;
declare function o6(f: (x: [number, string]) => void): 1;
declare function o6(f: any): 0;
declare function o7(x: { a?: { b?: number } }): 1;
declare function o7(x: any): 0;
declare function o8(x: { [k: string]: any }): 1;
declare function o8(x: any): 0;
declare const v1: Parameters<typeof p1>[0];
declare const v2: Parameters<typeof p2>[0];
declare const v3: Parameters<typeof p3>[0];
declare const v4: Parameters<typeof p4>[0];
type Has<X> = X extends { a?: number } ? 1 : 0;
type Tup<X> = X extends [number?] ? 1 : 0;
type Arr<X> = X extends any[] ? 1 : 0;
declare const k1: Has<Parameters<typeof p1>[0]>;
declare const k2: Arr<Parameters<typeof p2>[0]>;
declare const k3: Arr<Parameters<typeof p4>[0]>;
let h1 = take(p1); //=> { a?: number | undefined; }
let h2 = take(p2); //=> [(number | undefined)?, ...any[]] //TODO
let h3 = take(p3); //=> { a?: { b?: number | undefined; } | undefined; }
let h4 = elem(take(p2)); //=> any //TODO
let h5 = o1(v1); //=> 1
let h6 = o2(p1); //=> 1
let h7 = o3(p1); //=> 0 //TODO
let h8 = o4(v2); //=> 0
let h9 = o5(v2); //=> 0
let h10 = o6(p4); //=> 1
let h11 = o7(v3); //=> 1
let h12 = o8(v1); //=> 1 //TODO
let h13 = k1; //=> 1
let h14 = k2; //=> 1
let h15 = k3; //=> 1 //TODO
let h16 = call(({ a }, [b]) => {}); //=> [any, any]
let h17 = call(p1); //=> [{ a?: number | undefined; }]
let h18 = o2(({ a }) => {}); //=> 1
let h19 = o2(({ a = 2 }) => {}); //=> 1
let h20 = o6(([a, b]) => {}); //=> 1
let h21 = [1, 2].map(([a = 1]) => a); //=> any[] //TODO
let h22 = o4(v4); //=> 0
let h23 = o2(p3); //=> 0 //TODO
let h24 = o5(v4); //=> 0
let h25 = v2[0]; //=> number | undefined //TODO
let h26 = v4[1]; //=> string | undefined
let h27 = v1.a; //=> number | undefined
let h28 = p2([]); //=> void
