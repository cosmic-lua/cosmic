// Lays the database of a program for wasm out in parts, for a page that loads it by need,
// with what a start reads first in the first of them (host.mjs's `PartedBytes`).
//
//   node core/wasm/parts.mjs CORE DATABASE FOLDER [RUNS]
//
// CORE is the core for wasm that runs the program. FOLDER gets `index.json` and the parts, `0.wasm` and on, which are
// named so because web hosts compress a file of that type. RUNS is a module that exports `runs`, the words of each
// run of the program, or `{words, input}`: the pages they read lead, in the order they are read, and those of the
// first run, or of the first `starts`, are what the page waits for. It may export `files` too, the texts in the
// directory the program runs in (its `env`'s PWD, or /work), `env`, and `schemes`, the names of those the page has,
// each a stream here that says nothing. Without RUNS the program runs once with no words, until it waits.
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {Host, partPlaces} from './host.mjs';

const PAGE = 4096, PER = 64, RUN_MOST_MS = 5000;
const [core, carried, folder, given] = process.argv.slice(2);
const {runs = [[]], files = {}, env = {}, schemes = [], starts = 1} = given ? await import(pathToFileURL(path.resolve(given))) : {};
const home = env.PWD ?? '/work';
const database = fs.readFileSync(carried);
if (database.length % PAGE !== 0 || database.readUInt16BE(16) !== PAGE) throw new Error('its pages are not of 4096 bytes');

/** The pages one run reads, in order, into `first`. A program that waits is ended after some seconds. */
async function run(module, words, input, first) {
  const read = {size: database.length, flush() {}, read(into, at) {
    const part = database.subarray(at, at + into.length);
    for (let page = Math.floor(at / PAGE); page * PAGE < at + part.length; page++) first.add(page);
    into.set(part);
    return part.length;
  }};
  const at = {'/program.db': new Uint8Array()};
  for (const [name, text] of Object.entries(files)) at[`${home}/${name}`] = Buffer.from(text);
  const quiet = (_url, stream) => { queueMicrotask(() => stream.opened()); return {write() {}, close() {}}; };
  const host = new Host({args: ['cosmic', '--database', '/program.db', ...words], files: at,
    env: {...env, PWD: home}, schemes: Object.fromEntries(schemes.map(name => [name, quiet]))});
  host.parents(home + '/');
  host.nodes.get('/program.db').bytes = read;
  host.stdin.opened();
  if (input) host.stdin.push(Buffer.from(input));
  if (words.length > 0) host.stdin.end();
  let late;
  await Promise.race([host.run(module), new Promise(done => { late = setTimeout(done, RUN_MOST_MS); })]);
  clearTimeout(late);
}
const first = new Set(), module = await WebAssembly.compile(fs.readFileSync(core));
let start = 0;
for (const [at, one] of runs.entries()) {
  const {words, input} = Array.isArray(one) ? {words: one} : one, before = first.size;
  await run(module, words, input, first);
  console.log(`${words.join(' ')}: ${first.size - before} pages more`);
  if (at < starts) start = Math.ceil(first.size / PER);
}
const index = {size: database.length, page: PAGE, per: PER, start, first: [...first],
  sha256: createHash('sha256').update(database).digest('hex')};

const places = partPlaces(index), laid = Buffer.alloc(database.length);
places.forEach((place, page) => database.copy(laid, place * PAGE, page * PAGE, (page + 1) * PAGE));
fs.mkdirSync(folder, {recursive: true});
for (let part = 0; part * PER * PAGE < laid.length; part++) fs.writeFileSync(`${folder}/${part}.wasm`, laid.subarray(part * PER * PAGE, (part + 1) * PER * PAGE));
fs.writeFileSync(`${folder}/index.json`, JSON.stringify(index));
console.log(`${folder}: ${Math.ceil(laid.length / PAGE / PER)} parts, ${start} for a start, ${Math.ceil(first.size / PER)} for all runs`);
process.exit(0);
