// The parameter type mentions a type parameter that is not inferred yet.
declare function g<T>(x: T | T[]): 1;
declare function g(x: any): 0;
let b1 = g(5); //=> 1
let b2 = g([5]); //=> 1 //TODO
let b3 = g("s"); //=> 1
let b4 = g({ a: 1 }); //=> 1
declare function wrap<T>(value: T | readonly T[]): T[];
declare function wrap(value: unknown, n: number): 0;
let b5 = wrap(5); //=> number[] //TODO
declare function fn<A extends any[]>(f: (...a: A) => void): 1;
declare function fn(f: any): 0;
let b6 = fn((x: number) => {}); //=> 1
let b7 = fn(() => {}); //=> 1
declare const named: (x: number, y: string) => void;
let b8 = fn(named); //=> 1
declare function arr<T>(x: T[]): 1;
declare function arr(x: any): 0;
declare const anyArr: any[];
let b9 = arr(anyArr); //=> 1
declare function ret<T>(x: () => T): 1;
declare function ret(x: any): 0;
declare const anyValue: any;
let b10 = ret(() => anyValue); //=> 1
declare function opt<T>(f: (x?: T) => void): T;
let b11 = opt((x?: number) => {}); //=> number
declare function wrap2<T>(value: T | readonly T[]): T[];
declare function wrap2(value: any): any;
declare const num: number;
let b12 = wrap2(5); //=> number[] //TODO
let b13 = wrap2(num); //=> number[]
declare function ru2<A extends any[]>(...a: A | [number]): 1;
declare function ru2(...a: any[]): 0;
let b14 = ru2(1); //=> 1
