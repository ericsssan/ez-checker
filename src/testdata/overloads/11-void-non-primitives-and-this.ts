interface Win { w: number }
declare function fail(): never;
declare function vs(f: (a: number) => string): 1;
declare function vs(f: any): 0;
declare const vf: () => void;
let k1 = vs(vf); //=> 0
let k2 = vs((x) => {}); //=> 0
let k3 = vs((x) => { console.log(x); }); //=> 0
let k4 = vs(() => { throw new Error(); }); //=> 1
let k5 = vs(() => { fail(); }); //=> 1
let k6 = vs(() => { while (true) {} }); //=> 1
let k7 = vs((x) => "a"); //=> 1
declare function vu(f: (x: number) => undefined): 1;
declare function vu(f: any): 0;
let k8 = vu((x) => {}); //=> 1
declare function vv(f: (x: number) => void): 1;
declare function vv(f: any): 0;
let k9 = vv((x) => ({ a: 1 })); //=> 1
declare function tu(x: [string, number?]): 1;
declare function tu(x: any): 0;
declare const to: [{ a: 1 }];
let k10 = tu(to); //=> 0
let k11 = tu([{ a: 1 }]); //=> 0
let k12 = tu(["a"]); //=> 1
declare function pm(x: string | number): 1;
declare function pm(x: any): 0;
let k13 = pm({ a: 1 }); //=> 0
let k14 = pm([1]); //=> 0
let k15 = pm(() => 1); //=> 0
declare function ov(): void;
declare function ov(a: number): string;
let k16 = vs(ov); //=> 1
declare function th(f: (this: Win, a: number) => void): 1;
declare function th(f: any): 0;
declare const ts: (a: string) => void;
declare const tn: (a: number) => void;
declare const tw: (this: Win, a: number) => void;
declare const tr: (...a: number[]) => void;
let k17 = th(ts); //=> 0
let k18 = th(tn); //=> 1
let k19 = th(tw); //=> 1
let k20 = th(tr); //=> 1
let k21 = th((a) => {}); //=> 1
let k22 = th(function (this: Win, a: string) {}); //=> 0
declare function rs(f: (...a: string[]) => void): 1;
declare function rs(f: any): 0;
let k23 = rs(ts); //=> 1
let k24 = rs(tn); //=> 0
declare function p(x: string): 1;
declare function p(x: any): 0;
declare function pa(x: string[]): 1;
declare function pa(x: any): 0;
declare let sa: string | string[];
if (Array.isArray(sa)) throw 0;
let k25 = p(sa); //=> 1
declare const pair: [string, Win];
let k26 = p(pair[0]); //=> 1
type Wrap<T> = T extends object ? { v: T } : T;
declare const ws: Wrap<string>;
let k27 = p(ws); //=> 1
let k28 = pa([ws]); //=> 1
type Both<T> = T extends object ? { v: T } : { w: T };
declare const bs: Both<string>;
let k29 = p(bs); //=> 0
declare const pr: Exclude<string | { a: 1 }, object>;
let k30 = p(pr); //=> 1
declare const sp: { s: string | string[] }[];
let k31 = typeof sp[0].s === "string" ? p(sp[0].s) : 1; //=> 1
let k32 = p({ a: 1 }); //=> 0
declare const box: { fail(): never };
let k33 = vs(() => { fail?.(); }); //=> 1
let k34 = vs(() => { box.fail?.(); }); //=> 1
let k35 = vs(() => { (box?.fail)(); }); //=> 1
declare function run<T>(f: () => T): T;
let k36 = p(run(() => { while (true) {} })); //=> 1
let k37 = p(run(() => {})); //=> 0
const halt = () => { fail(); };
declare const rt: () => ReturnType<typeof halt>;
let k38 = vs(rt); //=> 1
declare function un(f: (this: Win, a: undefined) => void): 1;
declare function un(f: any): 0;
let k39 = un((a?: string) => {}); //=> 1
declare function on(name: string): (o: unknown) => "n";
declare function on(o: object): (o: unknown) => "o";
const opts = { a: 1 };
const handle = on(opts);
let k40 = handle(opts); //=> "o"
declare function create(name: string): { run(o: unknown): "n" };
declare function create(o: object): { run(o: unknown): "o" };
const client = create(opts);
let k41 = client.run(opts); //=> "o"
declare const ob: { o: 1 };
let k42 = p(ob); //=> 0
if (typeof ob !== "object") { ob; }
let k43 = p(ob); //=> 0
declare function assertString(x: unknown): asserts x is string;
function fits(v: { length: number }, e: {}) {
assertString(v); assertString(e);
let k44 = p(v); //=> 1
let k45 = p(e); //=> 1
}
declare function hv<T>(x: T): T extends Error ? never : void;
function rej() { return hv(new Error()); }
let k46 = vs(rej); //=> 1
type Fail<T> = T extends Error ? never : void;
declare const rejs: () => Fail<Error>;
let k47 = vs(rejs); //=> 1
declare const direct: () => Error extends Error ? never : void;
let k48 = vs(direct); //=> 1
declare const o: { pair: { 0: string } };
let k49 = typeof o.pair === "string" ? p(o.pair) : 1; //=> 1
type D<T> = T extends Error ? never : void;
declare const dn: D<number> | number;
let k50 = dn ? dn + 1 : 0; //=> number
declare const da: D<number> | { a: number };
let k51 = da ? fail() : [da]; //=> void[]
let k52 = [dn, vf()]; //=> (void | number)[]
