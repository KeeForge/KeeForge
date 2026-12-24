// The menu card's size and gap as content.js defines them, so that no check repeats the numbers.
import { readFileSync } from 'node:fs';
const [, literal] = readFileSync(new URL('../src/content.js', import.meta.url), 'utf8').match(/^const MENU = (\{.*\});$/m);
export const MENU = Object.fromEntries([...literal.matchAll(/(\w+): (\d+)/g)].map(([, name, value]) => [name, Number(value)]));
