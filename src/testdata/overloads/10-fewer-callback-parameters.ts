declare function pr(f: (x: { p: number }, y: number) => void): 1;
declare function pr(f: (x: { q: string }) => void): 2;
let j1 = pr(({ p }) => {}); //=> 1
let j2 = pr(({ p = 1 }) => {}); //=> 1
let j3 = pr(({ q }) => {}); //=> 1
let j4 = pr(({ p }, i) => {}); //=> 1
let j5 = pr((x) => {}); //=> 1
declare function ev(k: "a", f: (x: [number, string], i: number) => void): 1;
declare function ev(k: string, f: (x: [string]) => void): 2;
let j6 = ev("a", ([n, s]) => {}); //=> 1
let j7 = ev("a", ([n = 1]) => {}); //=> 1
let j8 = ev("b", ([n = "z"]) => {}); //=> 2
declare const one: (x: { p: number }) => void;
let j9 = pr(one); //=> 1
