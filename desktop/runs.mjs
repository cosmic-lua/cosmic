// What core/wasm/parts.mjs runs to learn which pages of cosmic's database come first: what a visitor meets, in that
// order. The page waits for what the first three read, so those are to be small: the tab's own node, a
// shell, and what it runs by itself, so that a network that goes away later ends no shell.
import {readFileSync} from 'fs';

const SAMPLES = Object.fromEntries(['samples', 'sequel'].flatMap(name => [...readFileSync(new URL(`../cmd/cosmic/tabos/${name}.tl`, import.meta.url), 'utf8').matchAll(/^  \["([^"]+)"\] = \[==\[\n(.*?)\]==\]/gms)]).map(([, name, text]) => [name, text]));

/** What the page gives a command (kernel.js), and the directory of the node's store. */
export const env = {HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', TAB_DATA: '/home/tab', COSMIC_BUILD_CACHE: '0'};
export const schemes = ['interrupt', 'complete', 'drawn', 'prompt'];
/** The files of the terminal's directory. */
export const files = {...SAMPLES, 'hello.tl': 'print("hello")\n'};
/** How many runs the page waits for. */
export const starts = 3;
/** What the page asks the node soon after its start, and what it asks for the agent. */
const ASKED = [{do: 'env'}, {do: 'command', words: ['agent', 'key']}, {do: 'components', html: '<c-stat value="1" label="a"/>'}, {do: 'markdown', text: '# a\n`b`'}, {do: 'highlight', name: 'a.tl', text: 'local a = 1'},
  {do: 'way', host: 'example.com'}, {do: 'measured', events: [{at: 1, kind: 'start', name: 'navigate', ms: 1, more: {}}], times: [{kind: 'ask', name: 'env', count: 1, total: 1, most: 1}]}, {do: 'desktop', agent: 1, line: '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'}];
/** The words of each run, and what it reads. */
export const runs = [
  ['desktop', '--node'], ['sh', '-i'], ['sh', '-c', 'cosmic --version; ls -l; cat notes.tl | head -2; grep Orion stars.csv | wc'], {words: ['desktop', '--node'], input: ASKED.map((ask, id) => JSON.stringify({id, ...ask}) + '\n').join('')}, ['--version'], ['sky.tl'],
  ['repl', '--prompt'], ['lost.tl'], ['hello.tl'], ['help'],
  ['sql', 'SELECT hours, degrees FROM stars WHERE constellation IS NULL', 'stars.csv'], ['notes.tl', 'Look', 'up'], ['qr', 'https://use.cosmic.as'],
  ['time', 'add', 'now', '90d'], ['archive', 'create', 'sky.zip', 'stars.csv', 'sky.tl'],
  ['json', '$.a', 'none.json'], ['docs', 'Fs.read'], ['fix', 'sky.tl'], ['check', 'sky.tl'],
  ['docs', 'read a csv file'], ['agent', '--help'], ['fetch', '--help'], ['bom'],
  ['git', '--help'], ['signal.tl'], ['postcard.tl'],
];
