export function greet(name: string): string {
    return formatGreeting(name);
}

function formatGreeting(name: string): string {
    return "hi " + name;
}

export class Widget {
    title: string = "widget";
}
