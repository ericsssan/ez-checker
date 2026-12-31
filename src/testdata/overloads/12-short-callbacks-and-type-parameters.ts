// A callback with fewer parameters than the overload gives it, where an overload
// has a type parameter in its return type.
interface Cat { kind: "cat"; id: number }
interface Dog { kind: "dog"; id: number }
declare const pets: (Cat | Dog)[];
declare const maybe: (string | null)[];
declare const nums: number[];
declare const strs: string[];
declare function isCat(p: Cat | Dog): p is Cat;
interface Box<E> {
  pick<S extends E>(f: (e: E, i: number) => e is S): S[];
  pick(f: (e: E, i: number) => unknown): E[];
  fold(f: (a: E, b: E) => E): E;
  fold(f: (a: E, b: E, i: number) => E, s: E): E;
  fold<U>(f: (a: U, b: E, i: number) => U, s: U): U;
  on(k: "a", f: (x: E, i: number) => void): 1;
  on(k: string, f: (x: E) => void): 2;
}
declare const box: Box<Cat | Dog>;
declare const nbox: Box<number>;
declare class Coll<E> {
  keep<S extends E>(f: (e: E, i: number) => e is S): S[];
  keep(f: (e: E, i: number) => unknown): E[];
  fold(f: (a: E, b: E) => E): E;
  fold(f: (a: E, b: E, i: number) => E, s: E): E;
  fold<U>(f: (a: U, b: E, i: number) => U, s: U): U;
}
declare const coll: Coll<Cat | Dog>;
declare const ncoll: Coll<number>;
let l1 = maybe.filter((x): x is string => x !== null); //=> string[] //TODO not S[]
let l2 = pets.filter(isCat); //=> Cat[] //TODO not S[]
let l3 = maybe.filter((x): x is string => x !== null).map(x => x.length); //=> number[]
let l4 = pets.filter(x => x.id > 1); //=> (Cat | Dog)[]
let l5 = pets.filter((x, i) => i > 0); //=> (Cat | Dog)[]
let l6 = pets.filter(() => true); //=> (Cat | Dog)[]
let l7 = nums.reduce((s: string[], n) => s.concat(String(n)), []); //=> string[] //TODO not number
let l8 = nums.reduce((m, n) => ({ ...m, [n]: n }), {} as Record<number, number>); //=> Record<number, number> //TODO not number
let l9 = nums.reduceRight((s: string[], n) => s.concat(String(n)), []); //=> string[] //TODO not number
let l10 = strs.reduceRight((m, s) => m.add(s), new Set<string>()); //=> Set<string> //TODO not string
let l11 = nums.reduce((a, b) => a + b); //=> number
let l12 = nums.reduceRight((a, b) => a + b); //=> number
// `number` between 0.2.0 and this rule.
let l13 = nums.reduce((a, b) => a + b, 0); //=> number //TODO
let l14 = box.pick(isCat); //=> Cat[] //TODO not unknown[]
let l15 = box.pick(x => x.id > 1); //=> (Cat | Dog)[]
let l16 = nbox.fold((s: string[], n) => s.concat(String(n)), []); //=> string[] //TODO not number
let l17 = nbox.fold((a, b) => a + b); //=> number
let l18 = box.on("a", x => {}); //=> 1
let l19 = box.on("b", () => {}); //=> 2
let l20 = coll.keep(isCat); //=> Cat[] //TODO not S[]
let l21 = coll.keep(x => x.id > 1); //=> (Cat | Dog)[]
let l22 = ncoll.fold((s: string[], n) => s.concat(String(n)), []); //=> string[] //TODO not number
let l23 = ncoll.fold((a, b) => a + b); //=> number
// The generic overload does not fit, and a short callback fits another one.
declare function ga(f: (a: string, b: number) => void): 1;
declare function ga<T>(f: (x: T, i: number) => T, s: T): T[];
declare function ga(f: any): 2;
declare function gb(f: (a: string, b: number) => void): 1;
declare function gb<T>(f: (x: T, i: number) => void, s: T): T[];
declare function gb(f: any): 2;
declare function gc(f: (a: string, b: number) => boolean): 1;
declare function gc<T>(f: (x: T, i: number) => T, s: T): T[];
declare function gc(f: (a: boolean) => void): 2;
declare function gd(f: (a: Cat, b: number) => boolean): 1;
declare function gd<T>(f: (x: T, i: number) => T, s: T): T[];
declare function gd(f: (a: boolean) => void): 2;
let l24 = ga((x) => {}); //=> 1 //TODO
let l25 = gb((x) => {}); //=> 1 //TODO
let l26 = gd((x) => true); //=> 1 //TODO
let l27 = gc(() => {}); //=> 2 //TODO
// An overloaded function as the callback is not turned down.
declare function sov(): void;
declare function sov(x: number): void;
declare function gs(f: (x: number, y: number) => void): 1;
declare function gs(f: (x: any) => unknown): 2;
declare function gs<V>(f: () => V): V;
let l28 = gs(sov); //=> 1
// `this`, optional and rest parameters are not required ones.
interface Win { w: number }
declare function gt(f: (this: Win, x: number) => void): 1;
declare function gt(x: any): 2;
declare function gt<V>(v: V, w: string): V;
let l29 = gt((x: number) => {}); //=> 1
declare function go(f: (x: number, y?: number) => void): 1;
declare function go(x: any): 2;
declare function go<V>(v: V, w: string): V;
let l30 = go((x) => {}); //=> 1
declare function gr(f: (...y: number[]) => void): 1;
declare function gr(x: any): 2;
declare function gr<V>(v: V, w: string): V;
let l31 = gr(() => {}); //=> 1
