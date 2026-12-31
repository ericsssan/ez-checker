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
