// A literal nested in the argument expression is an array to ez, a tuple to tsc.
declare function w(x: [number, number]): 1;
declare function w(x: any): 0;
declare const u: [number, number] | undefined;
let a1 = w(u ?? [1, 2]); //=> 1
let a2 = w([1, 2]!); //=> 1
declare function p(x: [number, number][]): 1;
declare function p(x: any): 0;
declare const nums: number[];
let a3 = p(nums.map(k => [k, 1])); //=> 1
declare function q(x: Promise<[number]>): 1;
declare function q(x: any): 0;
let a4 = q(Promise.resolve([1])); //=> 1
declare function s(f: () => Promise<[number, number]>): 1;
declare function s(f: any): 0;
let a5 = s(async () => [1, 2]); //=> 1
let a6 = w([1, 2]); //=> 1
let a7 = w((0, [1, 2])); //=> 1
let a8 = w(u ? u : [1, 2]); //=> 1
declare function sn(x: [string, number][]): 1;
declare function sn(x: any): 0;
let a9 = sn(nums.map(v => ["a", v])); //=> 1
declare function sa(x: string[]): 1;
declare function sa(x: any): 0;
let a10 = sa([..."ab"]); //=> 1
