interface HasLen { length: number; charAt(i: number): string }
interface Fix { toFixed(n?: number): string }
declare function s(x: HasLen): 1;
declare function s(x: any): 0;
let e1 = s("abc"); //=> 1
declare function n(x: Fix): 1;
declare function n(x: any): 0;
let e2 = n(5); //=> 1
declare const str: string;
let e3 = s(str); //=> 1
declare function wk(x: { a?: number } & { b?: string }): 1;
declare function wk(x: any): 0;
declare const onlyB: { b: string };
declare const neither: { c: string };
let e4 = wk(onlyB); //=> 0 //TODO
let e5 = wk({ a: 1 }); //=> 1
let e6 = wk(neither); //=> 0 //TODO
