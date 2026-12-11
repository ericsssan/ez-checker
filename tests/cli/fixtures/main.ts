import { greet, users, User } from "./util";

const message = greet("world");
const first = users[0];
const adults = users.filter(u => u.age >= 18).map(u => u.name);

function describe(u: User | undefined) {
    if (u === undefined) return "nobody";
    return `${u.name} (${u.age})`;
}
