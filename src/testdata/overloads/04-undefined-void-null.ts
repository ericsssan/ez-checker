declare function g(x?: number): 1;
declare function g(x: any): 0;
let d1 = g(null); //=> 0
let d2 = g(undefined); //=> 1 //TODO
let d3 = g(); //=> 1
declare function v(x: void): 1;
declare function v(x: any): 0;
let d4 = v(undefined); //=> 1
declare function v2(x: number, y: void): 1;
declare function v2(x: number, y?: any): 0;
let d5 = v2(1); //=> 1
declare function cb(f: (x: number) => undefined): 1;
declare function cb(f: any): 0;
let d6 = cb((x) => {}); //=> 1
let d7 = cb((x) => undefined); //=> 1
let d8 = cb(() => {}); //=> 1
