// What core/wasm/parts.mjs runs to learn which pages of cosmic's database come first: what a visitor meets, in that
// order. The page waits for what the first of them reads, so that one is to be small.
import {SAMPLES} from './web/samples.js';

/** The files of the terminal's directory. */
export const files = {...SAMPLES, 'hello.tl': 'print("hello")\n'};
/** The words of each run. */
export const runs = [
  ['sh', '-i'], ['sh', '-c', 'ls -l; cat notes.tl | head -2; grep Orion stars.csv | wc'], ['--version'], ['sky.tl'],
  ['repl', '--prompt'], ['oops.tl'], ['hello.tl'], ['help'],
  ['sql', 'SELECT name, magnitude FROM stars', 'stars.csv'], ['notes.tl', 'Look', 'up'], ['qr', 'https://use.cosmic.as'],
  ['time', 'add', 'now', '90d'], ['hash', 'stars.csv'], ['archive', 'create', 'sky.zip', 'stars.csv', 'sky.tl'],
  ['json', '$.a', 'none.json'], ['docs', 'Fs.read'], ['fix', 'sky.tl'], ['check', 'sky.tl'],
  ['docs', 'read a csv file'], ['agent', '--help'], ['fetch', '--help'], ['bom'],
  ['git', '--help'],
];
