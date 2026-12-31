function g1({ a: { b = 1 } = {} }) {} //=> ({ a: { b } }: { a?: { b?: number | undefined; } | undefined; }) => void
function g2([[a = 1]]) {} //=> ([[a]]: [[(number | undefined)?]]) => void
function g3([[a = 1] = []] = []) {} //=> ([[a]]?: [([(number | undefined)?] | undefined)?]) => void
function g4({ a = 1, b }) {} //=> ({ a, b }: { a?: number | undefined; b: any; }) => void
function g5({ a: { b = 1, ...r } }) {} //=> ({ a: { b, ...r } }: { a: { [x: string]: any; b?: number | undefined; }; }) => void
let g6 = ({ b = 1 }) => {}; //=> ({ b }: { b?: number | undefined; }) => void
declare const t7: [number, string?];
declare const t8: readonly [number?, ...string[]];
let g7 = t7; //=> [number, (string | undefined)?] //TODO
let g8 = t8; //=> readonly [(number | undefined)?, ...string[]] //TODO
