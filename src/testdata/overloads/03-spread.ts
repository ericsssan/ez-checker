declare function e(x: number): 1;
declare function e(...x: any[]): 0;
declare const anyArr: any[];
declare const numberArr: number[];
let c1 = e(...anyArr); //=> 0
let c2 = e(...numberArr); //=> 0 //TODO
declare function f(x: number, y: number): 1;
declare function f(...x: number[]): 0;
let c3 = f(...numberArr); //=> 0 //TODO
declare const t2: [string, number];
declare function sn(x: (string | number)[]): 1;
declare function sn(x: any): 0;
let c4 = sn([...t2]); //=> 1
declare function ru(...a: [string] | [number, string]): 1;
declare function ru(...a: any[]): 0;
let c5 = ru("a"); //=> 1
let c6 = ru(1, "a"); //=> 1
declare function lr(...a: [x: number, y?: string]): 1;
declare function lr(...a: any[]): 0;
let c7 = lr(1); //=> 1
let c8 = lr(1, "s"); //=> 1
let c9 = lr(1, 2); //=> 0 //TODO
