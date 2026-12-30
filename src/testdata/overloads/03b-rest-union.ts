declare function r1(...a: [] | [number]): 1;
declare function r1(...a: any[]): 0;
let g1 = r1(1); //=> 1
let g2 = r1(); //=> 1
declare function r2(...a: [x: string] | [x: number, y: string]): 1;
declare function r2(...a: any[]): 0;
let g3 = r2("a"); //=> 1
let g4 = r2(1, "a"); //=> 1
type U = [string] | [number, string];
declare function r3(...a: U): 1;
declare function r3(...a: any[]): 0;
let g5 = r3("a"); //=> 1
declare function r4(k: number, ...a: [string] | [number, string]): 1;
declare function r4(...a: any[]): 0;
let g6 = r4(1, "a"); //=> 1
declare function r5(...a: [{ a: number }] | [string, number]): 1;
declare function r5(...a: any[]): 0;
let g7 = r5({ a: 1 }); //=> 1
let g8 = r5("s", 1); //=> 1
declare function r6(...a: [string, number] | [number]): 1;
declare function r6(...a: any[]): 0;
let g9 = r6(1); //=> 1
let g10 = r6("s", 1); //=> 1
declare function r7(...a: readonly [string] | readonly [number, string]): 1;
declare function r7(...a: any[]): 0;
let g11 = r7("a"); //=> 1
