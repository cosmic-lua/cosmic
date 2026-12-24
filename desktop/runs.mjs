// What core/wasm/parts.mjs runs to learn which pages of cosmic's database come first: what a visitor meets, in that
// order. The page waits for what the first two read, so those are to be small: a shell, and
// what it runs by itself, so that a network that goes away later ends no shell.
import {readFileSync} from 'fs';

const SAMPLES = Object.fromEntries([...readFileSync(new URL('../cmd/tabos/samples.tl', import.meta.url), 'utf8').matchAll(/^  \["([^"]+)"\] = \[==\[\n(.*?)\]==\]/gms)].map(([, name, text]) => [name, text]));

/** The files of the terminal's directory. */
export const files = {...SAMPLES, 'hello.tl': 'print("hello")\n'};
/** How many runs the page waits for. */
export const starts = 2;
/** The words of each run. */
export const runs = [
  ['sh', '-i'], ['sh', '-c', 'ls -l; cat notes.tl | head -2; grep Orion stars.csv | wc'], ['--version'], ['sky.tl'],
  ['repl', '--prompt'], ['lost.tl'], ['hello.tl'], ['help'],
  ['sql', 'SELECT hours, degrees FROM stars WHERE constellation IS NULL', 'stars.csv'], ['notes.tl', 'Look', 'up'], ['qr', 'https://use.cosmic.as'],
  ['time', 'add', 'now', '90d'], ['hash', 'stars.csv'], ['archive', 'create', 'sky.zip', 'stars.csv', 'sky.tl'],
  ['json', '$.a', 'none.json'], ['docs', 'Fs.read'], ['fix', 'sky.tl'], ['check', 'sky.tl'],
  ['docs', 'read a csv file'], ['agent', '--help'], ['fetch', '--help'], ['bom'],
  ['git', '--help'],
];
