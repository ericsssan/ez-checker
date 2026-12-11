export interface User {
    name: string;
    age: number;
}

export function greet(name: string): string {
    return `Hello, ${name}!`;
}

export const users: User[] = [{ name: "Ada", age: 36 }];
