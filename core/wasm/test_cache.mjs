// Makes the cache with which `cosmic test` starts in a page, in a clone of cosmic: without it, the first run there
// compiles all of cosmic, for minutes.
//
//   node --max-old-space-size=8000 core/wasm/test_cache.mjs FOLDER TREE OUT
//
// FOLDER is what core/wasm/parts.mjs wrote of cosmic itself, and TREE a clean checkout of the commit it was built from. OUT
// gets the file for `~/.cache/cosmic/build/cache.db` (mode 0600, in directories of mode 0700). Its rows are named by the
// code that made them, so with another build of cosmic it is no danger, and of less help. A build drops the rows that none
// used for 30 days, so a page needs a new file each month. The last line printed is the build, as JSON: the commit of TREE, and
// the SHA-256 of the core and of the index of the parts, which holds that of the database.
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import fs from 'node:fs';
import {Host, PartedBytes} from './host.mjs';

const [folder, tree, out] = process.argv.slice(2);
if (!out) { console.error('usage: node core/wasm/test_cache.mjs FOLDER TREE OUT'); process.exit(2); }
const git = (...words) => execFileSync('git', ['-C', tree, ...words], {encoding: 'utf8', maxBuffer: 1 << 28});
if (git('status', '--porcelain') !== '') throw new Error(`${tree} is not a clean checkout`);

const commit = git('rev-parse', 'HEAD').trim();

const CACHE = '/root/.cache/cosmic/build/cache.db', EDITED = 'cosmic/csv.tl', TEST = 'cosmic/csv_test.tl';
const text = fs.readFileSync(`${folder}/index.json`), index = JSON.parse(text), parts = [];
for (let at = 0; at * index.per * index.page < index.size; at++) parts.push(new Uint8Array(fs.readFileSync(`${folder}/${at}.wasm`)));
const files = {'/bin/cosmic': new PartedBytes({...index, url: folder}, parts)};
for (const name of git('ls-files', '-z').split('\0').filter(Boolean)) files[`/work/${name}`] = new Uint8Array(fs.readFileSync(`${tree}/${name}`));
const core = fs.readFileSync(`${folder}.core.wasm`), module = await WebAssembly.compile(core);

let before;
/** One run of the test, on the files the last one left. `wrong` is what it must not say. */
async function test(wrong) {
  const said = [];
  const host = new Host({args: ['cosmic', '--database', '/bin/cosmic', 'test', TEST], files: before ? {} : files,
    env: {PWD: '/work', HOME: '/root', TERM: 'dumb'}, out: (_, bytes) => { said.push(Buffer.from(bytes)); process.stderr.write(bytes); }});
  if (before) {
    for (const [name, node] of before.nodes) host.nodes.set(name, node);
    host.shared.inodes = Math.max(host.shared.inodes, before.shared.inodes);
  } else host.parents('/root/');
  before = host;
  host.stdin.opened();
  host.stdin.end();
  const status = await host.run(module);
  if (status !== 0) throw new Error(`cosmic test ${TEST} ended with status ${status}`);
  const found = Buffer.concat(said).toString().match(wrong);
  if (found) throw new Error(`the cache would not help: ${found[0]}`);
}
await test(/the tool is stale.*|the tree's C.*|.*building without them.*/);
// The first change of a person makes the tool anew, with every module of the tree: a comment here does the same.
const {bytes} = before.nodes.get(`/work/${EDITED}`), at = bytes.size;
bytes.write(new TextEncoder().encode('\n-- An edit.\n'), at);
before.nodes.get(`/work/${EDITED}`).time = Date.now() + 1000;
await test(/.*building without them.*/);

const {nodes} = before, cache = nodes.get(CACHE).bytes, held = new Uint8Array(cache.size);
cache.read(held, 0);
fs.writeFileSync(out, held);
const digest = data => createHash('sha256').update(data).digest('hex');
console.log(JSON.stringify({commit, core: digest(core), index: digest(text), bytes: held.length}));
process.exit(0);
