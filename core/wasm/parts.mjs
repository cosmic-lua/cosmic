// Lays a program for wasm out for a page that loads it by need: the bare core once, and the program's database in parts,
// with what a start reads first in the first of them (host.mjs's `PartedBytes`).
//
//   node core/wasm/parts.mjs PROGRAM FOLDER [RUNS]
//
// PROGRAM is what `cosmic build --arch wasi-wasm32` or `cosmic pack` writes. `FOLDER.core.wasm` gets the core it was
// written on, and FOLDER `index.json` and the parts, `0.wasm` and on, which are named so because web hosts compress a
// file of that type. RUNS is a module that exports `runs`, the words of each run of the program: the pages they read lead,
// in the order they are read, and those of the first run, or of the first `starts`, are what the page waits for. It may
// export `files` too, the texts in the directory the program runs in (its `env`'s PWD, or /work), `env`, and `schemes`, the
// names of those the page has, each a stream here that says nothing. Without RUNS the program runs once with no words,
// until it waits.
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {Host, partPlaces} from './host.mjs';

const PAGE = 4096, PER = 64, RUN_MOST_MS = 5000;
const [program, folder, given] = process.argv.slice(2);
const {runs = [[]], files = {}, env = {}, schemes = [], starts = 1} = given ? await import(pathToFileURL(path.resolve(given))) : {};
const home = env.PWD ?? '/work';
// CORE+DATABASE names the two in files of their own: a database that `cosmic build` did not put in a core.
const [bytes, apart_from] = program.split('+').map(file => fs.readFileSync(file));

/** The unsigned LEB128 number at `at`, and where what follows it is. */
function number(from, at) {
  let value = 0, scale = 1, byte;
  do { byte = from[at++]; value += (byte & 127) * scale; scale *= 128; } while (byte > 127);
  return {value, after: at};
}
function leb(value) {
  const out = [];
  do { out.push(value % 128 + (value > 127 ? 128 : 0)); value = Math.floor(value / 128); } while (value > 0);
  return Buffer.from(out);
}
/** Takes a program apart into the core and the database: what internal/build/wasm_program.tl puts together, which adds
 *  the database as the last data segment but one, its pages to the memory, and a segment over the core's record. */
function apart() {
  const MEMORY = 5, DATA = 11, COUNT = 12;
  // The data's section ends in what was added; the core's name may follow it.
  let last = 8;
  for (let at = 8, id; id !== DATA; at = last) {
    id = bytes[at];
    const {value, after} = number(bytes, at + 1);
    last = after + value;
  }
  const size = bytes.readUInt32LE(last - 4);
  let database;
  // The segment over the record: a flag, `i32.const`, an address of 1 to 5 bytes, `end`, a length of 1 byte, and 8 more.
  for (let over = 13; over <= 17 && !database; over++) {
    const at = last - over - size;
    if (at > 0 && bytes.toString('latin1', at, at + 16) === 'SQLite format 3\0') database = bytes.subarray(at, at + size);
  }
  if (!database) throw new Error(`${program} carries no database`);
  const out = [bytes.subarray(0, 8)];
  for (let at = 8; at < bytes.length;) {
    const id = bytes[at], {value, after} = number(bytes, at + 1);
    let body = bytes.subarray(after, after + value);
    at = after + value;
    if (id === MEMORY) body = Buffer.concat([body.subarray(0, 2), leb(number(body, 2).value - Math.ceil(size / 65536))]);
    if (id === COUNT) body = leb(number(body, 0).value - 2);
    if (id === DATA) {
      const segments = number(body, 0);
      // Before its bytes: a flag, `i32.const`, a page-aligned address, `end` and its length.
      let end = database.byteOffset - body.byteOffset - leb(size).length - 1;
      while (body[end] !== 0x41 || body[end - 1] !== 0) end--;
      body = Buffer.concat([leb(segments.value - 2), body.subarray(segments.after, end - 1)]);
    }
    out.push(Buffer.from([id]), leb(body.length), body);
  }
  return {core: Buffer.concat(out), database};
}
const {core, database} = apart_from ? {core: bytes, database: apart_from} : apart();
if (database.length % PAGE !== 0 || database.readUInt16BE(16) !== PAGE) throw new Error('its pages are not of 4096 bytes');

/** The pages one run reads, in order, into `first`. A program that waits is ended after some seconds. */
async function run(module, words, first) {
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
  if (words.length > 0) host.stdin.end();
  let late;
  await Promise.race([host.run(module), new Promise(done => { late = setTimeout(done, RUN_MOST_MS); })]);
  clearTimeout(late);
}
const first = new Set(), module = await WebAssembly.compile(core);
let start = 0;
for (const [at, words] of runs.entries()) {
  const before = first.size;
  await run(module, words, first);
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
fs.writeFileSync(`${folder}.core.wasm`, core);
console.log(`${folder}: ${Math.ceil(laid.length / PAGE / PER)} parts, ${start} for a start, ${Math.ceil(first.size / PER)} for all runs`);
process.exit(0);
