// Checks core/wasm/host.mjs, and a page's https by worker_http.mjs, under Node, with a stand-in for the browser's
// private storage that can stop at any call:
//
//   node core/wasm/host_check.mjs CORE [RUNS] [PROGRAM]
//
// CORE is a built core (`bin/zig build wasm`), whose cipher seals the files.
// It stops the storage in RUNS runs, 200 unless told, each from a seed of its
// own, and prints the seed of what fails.
// PROGRAM is internal/ci/testdata/wasm/cmd/page built with `--arch wasi-wasm32`: it is
// run too, twice over the same files, and once from parts of it, as
// internal/build/page_parts.tl lays a database out.

import assert from 'node:assert/strict';
import {once} from 'node:events';
import {existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {Worker} from 'node:worker_threads';
import {deflateSync} from 'node:zlib';
import {BlobBytes, Host, PartedBytes, Policy, PrivateFiles, SharedBytes, SharedFiles, loadProgram, locked, partPlaces} from './host.mjs';
import {Disk} from './disk.mjs';
import {Keys, Signer} from './keys.mjs';
import {offerServices} from './services.mjs';
import {fetching} from './worker_http.mjs';

const [core, runs = '200', program] = process.argv.slice(2);
const module = await WebAssembly.compile(readFileSync(core));
// What PROGRAM prints for each word, in a page as in the native host (core/native/host_check.tl).
const cases = JSON.parse(readFileSync(new URL('host_cases.json', import.meta.url)), (_, lines) => Array.isArray(lines) ? lines.map(line => line + '\n').join('') : lines);

let state = 1;
const random = below => {
  state = (Math.imul(state, 1103515245) + 12345) >>> 0;
  return (state >>> 8) % below;
};

// The storage. A call after the stop fails, as nothing runs then. `room` is
// what the disk still takes. As in Chrome, an open file takes twice what it had when it needs more, or is
// refused, and gives that back only as it is closed; with `exact` it takes what it is long.
const pools = new Map(), storage = {stopped: false, calls: Infinity, room: Infinity, exact: false};
// As the browser's own errors are, one that a program is told of as an error of the disk.
class Stop extends DOMException {}
const resized = (bytes, size) => {
  const copy = new Uint8Array(size);
  copy.set(bytes.subarray(0, size));
  return copy;
};
const written = (bytes, from, at) => {
  const copy = resized(bytes, Math.max(bytes.length, at + from.length));
  copy.set(from, at);
  return copy;
};
const step = () => {
  if (storage.stopped || storage.calls-- <= 0) {
    storage.stopped = true;
    throw new Stop();
  }
};
// What the browser says of a file that is open: Safari has a name of its own for it.
let held_name = 'NoModificationAllowedError';
class Handle {
  constructor(file) {
    if (file.held) throw new DOMException('held', held_name);
    this.file = file;
    this.taken = file.bytes.length;
    file.held = true;
  }
  /** Takes the place of `size` bytes, and says whether the disk has it. */
  takes(size) {
    let next = storage.exact ? size : this.taken;
    if (!storage.exact && size > next) for (next = 65536; next < size;) next *= 2;
    if (next - this.taken > storage.room) return false;
    storage.room -= next - this.taken;
    this.taken = next;
    return true;
  }
  getSize() { return this.file.bytes.length; }
  read(into, {at}) {
    const part = this.file.bytes.subarray(at, at + into.length);
    into.set(part);
    return part.length;
  }
  write(from, {at}) {
    step();
    if (!this.takes(Math.max(this.file.bytes.length, at + from.length))) {
      if (random(2)) throw new DOMException('full', 'QuotaExceededError');
      from = from.subarray(0, Math.max(0, this.file.bytes.length - at));
    }
    this.file.waiting.push({from: from.slice(), at});
    // In place, where no flush has these bytes too: a commit writes one block after another.
    if (this.file.bytes !== this.file.kept && at + from.length <= this.file.bytes.length) this.file.bytes.set(from, at);
    else this.file.bytes = written(this.file.bytes, from, at);
    return from.length;
  }
  truncate(size) {
    step();
    if (!this.takes(size)) throw new DOMException('full', 'QuotaExceededError');
    this.file.waiting.push({size});
    this.file.bytes = resized(this.file.bytes, size);
  }
  flush() {
    step();
    this.file.kept = this.file.bytes;
    this.file.waiting = [];
  }
  close() {
    this.file.held = false;
    storage.room += this.taken - this.file.bytes.length;
  }
}
const fileHandle = file => ({kind: 'file', createSyncAccessHandle: async () => new Handle(file)});
const directory = files => ({
  getFileHandle: async name => {
    if (!files.has(name)) files.set(name, {bytes: new Uint8Array(), kept: new Uint8Array(), waiting: [], held: false});
    return fileHandle(files.get(name));
  },
  async *entries() { for (const [name, file] of [...files]) yield [name, fileHandle(file)]; },
});
const turns = {}, single = new Map(), root = {getDirectoryHandle: async name => {
  if (!pools.has(name)) pools.set(name, new Map());
  return directory(pools.get(name));
}, getFileHandle: async name => {
  if (!single.has(name)) single.set(name, new Blob());
  return {getFile: async () => single.get(name), createWritable: async () => {
    const parts = [];
    return {write: async part => { parts.push(part); }, close: async () => { single.set(name, new Blob(parts)); }};
  }};
}};
Object.defineProperty(globalThis, 'navigator', {value: {storage: {getDirectory: async () => root}, locks: {request: (name, body) => (turns[name] = (turns[name] ?? Promise.resolve()).catch(() => {}).then(body))}}, configurable: true});

/** What is there after a stop: all that the calls did, or, after a loss of power, what each file had at its last flush
 *  and any of the calls since, whole, cut short at a sector, or with zeros for its bytes. */
function afterStop(power) {
  for (const file of [...pools.values()].flatMap(files => [...files.values()])) {
    if (power) {
      file.bytes = file.kept;
      for (const {from, at, size} of file.waiting) {
        const fate = random(5);
        if (fate === 0) continue;
        if (size !== undefined) file.bytes = resized(file.bytes, size);
        else if (fate === 1) file.bytes = written(file.bytes, from.subarray(0, 512 * random(Math.ceil(from.length / 512) + 1)), at);
        else file.bytes = written(file.bytes, fate === 2 ? from.map(() => 0) : from, at);
      }
    }
    Object.assign(file, {kept: file.bytes, waiting: [], held: false});
  }
  Object.assign(storage, {stopped: false, calls: Infinity, room: Infinity});
}

const key = new Uint8Array(32).fill(7), sealed = {key, module, spare: 8};
const contents = file => {
  const bytes = new Uint8Array(file.size);
  assert.equal(file.read(bytes, 0), file.size);
  return bytes;
};
const isFull = error => error.errno === 51 || error.name === 'QuotaExceededError';

/** `n`, and now and then so much more that a commit comes in the middle of a write. */
const large = n => random(40) ? n : n * (50 + random(600));
/** The name of one of five files, two of them the journal of a database, which keeps its room. */
const some = () => { const number = random(5); return '/f' + number + (number > 2 ? '-journal' : ''); };
/** One change of a file of `pool`, as a program makes them, and the same of `model`, name to bytes. */
function change(pool, model) {
  const path = some(), named = pool.named, before = model.get(path) ?? new Uint8Array();
  const file = named.get(path) ?? pool.create(path, 'file');
  model.set(path, before);
  const kind = random(12);
  if (kind < 6) {
    const at = random(4) ? random(before.length + 1) : random(large(20000)), from = new Uint8Array(1 + random(large(random(3) ? 300 : 12000))).fill(1 + random(255));
    file.write(from, at);
    model.set(path, written(before, from, at));
  } else if (kind < 8) {
    const size = random(large(15000));
    file.resize(size);
    model.set(path, resized(before, size));
  } else if (kind < 9) {
    file.flush();
  } else if (kind < 10) {
    pool.remove(file, path);
    pool.release(file);
    model.delete(path);
  } else {
    const to = some(), old = named.get(to);
    if (to === path) return;
    pool.move(file, path, to);
    if (old) {
      pool.remove(old, null);
      pool.release(old);
    }
    model.set(to, before);
    model.delete(path);
  }
}

/** A pool holds what the program wrote, over many openings. */
async function agrees() {
  const model = new Map();
  for (let opening = 0; opening < 12; opening++) {
    const pool = await PrivateFiles.open('sealed', sealed);
    assert.deepEqual(new Map(pool.list().map(({path, bytes}) => [path, contents(bytes)])), model);
    for (let i = 0; i < 60; i++) {
      change(pool, model);
      for (const [path, bytes] of model) assert.equal(pool.named.get(path).size, bytes.length);
      const [path, bytes] = [...model][random(model.size)] ?? [];
      if (path) assert.deepEqual(contents(pool.named.get(path)), bytes);
    }
    pool.close();
  }
}

/** A block that was written or read is not read from the storage again, of any file, and none is that of a file gone. */
async function holds() {
  const pool = await PrivateFiles.open('held', sealed), files = ['/a', '/b'].map(path => pool.create(path, 'file'));
  const text = files.map((file, i) => new Uint8Array(3 * 4096 + 5).fill(i + 1));
  files.forEach((file, i) => file.write(text[i], 0));
  pool.commit();
  const kept = files.map(file => file.handle.file.bytes);
  for (const file of files) file.handle.file.bytes = new Uint8Array(kept[0].length);
  files.forEach((file, i) => assert.deepEqual(contents(file), text[i]));
  files.forEach((file, i) => { file.handle.file.bytes = kept[i]; });
  pool.remove(files[0], '/a');
  pool.release(files[0]);
  const numbers = () => [...pool.held.keys()].map(key => key - files[1].number * 2 ** 32);
  assert.deepEqual(numbers(), [0, 1, 2, 3]);
  // The most that are held, and the one used last stays longest.
  files[1].resize(2048 * 4096);
  pool.commit();
  files[1].load(0);
  files[1].resize(2050 * 4096);
  pool.commit();
  assert.equal(pool.held.size, 2048);
  assert(numbers().includes(0) && !numbers().includes(1) && !numbers().includes(2));
  files[1].resize(5);
  pool.commit();
  assert.deepEqual(numbers(), [0]);
  pool.close();
}

/** After a stop at any call, every file a sealed pool names can be read, and all it holds is what one commit kept. */
async function stops(seed) {
  state = seed;
  pools.clear();
  const power = seed % 3 > 0, full = seed % 4 === 0;
  storage.exact = seed % 8 === 0;
  let last = [new Map()];
  for (let opening = 0; opening < 4; opening++) {
    const pool = await PrivateFiles.open('p', sealed);
    const found = new Map(pool.list().map(({path, bytes}) => [path, contents(bytes)]));
    // Names change at once and bytes at a commit, so bytes are held to what some commit had under any name.
    for (const bytes of found.values()) {
      assert(last.some(kept => [...kept.values(), new Uint8Array()].some(one => Buffer.compare(one, bytes) === 0)), 'a file holds what no commit kept');
    }
    const model = new Map(found), commit = pool.commit;
    last = [new Map(found)];
    pool.commit = function () {
      last.push(new Map([...this.named].map(([path, file]) => [path, contents(file)])));
      try { commit.call(this); } catch (error) { throw isFull(error) ? new Error('a commit was refused') : error; }
      for (const file of this.named.values()) assert.equal(file.length, file.handle.getSize());
    };
    storage.calls = random(200);
    if (full) storage.room = random(random(2) ? 100_000 : 10_000_000);
    try {
      for (let i = 0; i < 100; i++) {
        try { change(pool, model); } catch (error) { if (!isFull(error)) throw error; }
      }
      storage.stopped = true;
    } catch (error) { if (!(error instanceof Stop)) throw error; }
    afterStop(power);
  }
}

/** A full storage refuses a write that needs more of it, and nothing else: what was accepted is kept, at a commit or by the
 *  opening after a stop, and can be changed and made less. */
async function fills() {
  for (const exact of [false, true]) for (const [room, piece] of [[2 ** 20, 65536], [6 * 2 ** 20, 65536], [20 * 2 ** 20, 300_001], [20 * 2 ** 20, 7 * 2 ** 20]]) {
    storage.exact = exact;
    let pool = await PrivateFiles.open('full', sealed), size = 0;
    const model = new Map(), write = (path, from, at) => {
      pool.named.get(path).write(from, at);
      model.set(path, written(model.get(path), from, at));
    };
    const holds = async stops => {
      const left = storage.room;
      if (stops) afterStop(stops === 'power'); else pool.close();
      if (stops) storage.room = left;
      pool = await PrivateFiles.open('full', sealed);
      assert.deepEqual(new Map(pool.list().map(({path, bytes}) => [path, contents(bytes)])), model);
    };
    for (const path of ['/a.db', '/a.db-journal', '/b', '/empty']) { pool.create(path, 'file'); model.set(path, new Uint8Array()); }
    write('/b', new Uint8Array(50_000).fill(9), 0);
    storage.room = room;
    const fill = () => assert.throws(() => { for (;; size += piece) write('/a.db', new Uint8Array(piece).fill(1 + size % 250), size); }, isFull);
    fill();
    const grown = size;
    // Each of these is refused or done, whole, and holds up nothing that comes after it.
    const tries = work => { try { work(); } catch (error) { assert(isFull(error), error); } };
    tries(() => write('/a.db-journal', new Uint8Array(8 * 2 ** 20).fill(3), 0));
    assert.throws(() => pool.named.get('/b').resize(2 ** 29), isFull);
    write('/b', new Uint8Array(50_000).fill(8), 0);
    if (grown) write('/a.db', new Uint8Array(grown).fill(2), 0);
    pool.commit();
    const kept = new Map(model);
    // Room for what the next opening does not know of.
    storage.room += 200_000;
    tries(() => write('/b', new Uint8Array(3000).fill(7), 50_000));
    model.clear();
    for (const [path, bytes] of kept) model.set(path, bytes);
    await holds('stop');
    await holds('power');
    pool.remove(pool.named.get('/empty'), '/empty');
    model.delete('/empty');
    for (const path of ['/a.db', '/a.db-journal']) {
      pool.named.get(path).resize(100);
      model.set(path, resized(model.get(path), 100));
      pool.commit();
    }
    await holds();
    write('/a.db', new Uint8Array(50_000).fill(4), 100);
    await holds();
    pool.close();
    pools.delete('full');
    storage.room = Infinity;
    // A commit comes in the middle of a write to a file that was cut before.
    pool = await PrivateFiles.open('full', sealed);
    model.clear();
    pool.create('/c', 'file');
    model.set('/c', new Uint8Array());
    write('/c', new Uint8Array(8 * 2 ** 20).fill(1), 0);
    pool.commit();
    const c = pool.named.get('/c');
    c.resize(0);
    model.set('/c', new Uint8Array());
    storage.room = 0;
    write('/c', new Uint8Array(7 * 2 ** 20).fill(2), 0);
    pool.commit();
    write('/c', new Uint8Array(100).fill(3), 4_500_000);
    pool.commit();
    assert.equal(c.length, c.handle.getSize());
    // One far away is refused, and takes nothing.
    storage.room = Infinity;
    assert.throws(() => c.write(new Uint8Array(1), 3 * 2 ** 30), isFull);
    assert.equal(c.length, c.handle.getSize());
    assert(c.length < 9 * 2 ** 20);
    await holds();
    pool.close();
    pools.delete('full');
    // A pool that is made where there is little: what it accepts it keeps.
    model.clear();
    storage.room = 3 * 2 ** 20;
    pool = await PrivateFiles.open('full', sealed);
    pool.create('/d', 'file');
    model.set('/d', new Uint8Array());
    size = 0;
    tries(() => { for (; size < 2 ** 24; size += 65536) write('/d', new Uint8Array(65536).fill(1), size); });
    await holds();
    pool.close();
    pools.delete('full');
    storage.room = Infinity;
  }
  // A full storage takes a journal of 800,000 bytes where the disk ever had a short one, after a stop or a new opening too. An empty one
  // keeps no more than its room over an opening.
  for (const how of ['open', 'close', 'stop', 'power']) for (const size of [1000, 3 * 2 ** 20]) for (const committed of [false, true]) {
    storage.exact = true;
    let pool = await PrivateFiles.open('full', sealed), file = pool.create('/a.db-journal', 'file');
    const again = async () => {
      if (how === 'open') return;
      if (how === 'close') pool.close(); else afterStop(how === 'power');
      storage.room = 0;
      pool = await PrivateFiles.open('full', sealed);
      file = pool.named.get('/a.db-journal');
    };
    file.write(new Uint8Array(size).fill(1), 0);
    if (committed) pool.commit();
    file.resize(0);
    pool.commit();
    storage.room = 0;
    for (let round = 0; round < 3; round++) {
      await again();
      assert.equal(file.size, 0);
      if (how !== 'open') assert.equal(file.length, 8192 + 2 ** 20);
      const bytes = new Uint8Array(800_000).fill(2 + round);
      file.write(bytes, 0);
      if (round < 2) pool.commit();
      assert.deepEqual(contents(file), bytes);
      file.resize(round * 5000);
      pool.commit();
      await again();
      assert.deepEqual(contents(file), bytes.subarray(0, round * 5000));
      file.resize(0);
      pool.commit();
      assert.equal(file.length, file.handle.getSize());
    }
    pool.close();
    pools.delete('full');
    storage.room = Infinity;
    // A commit in the middle of a write leaves the place of what is not written yet; one that cut the bytes gives it back.
    pool = await PrivateFiles.open('full', sealed);
    file = pool.create('/a.db-journal', 'file');
    const long = new Uint8Array(3 * 2 ** 20).fill(1), other = pool.create('/b', 'file');
    file.write(long, 0);
    other.write(new Uint8Array(1000 * 4096), 0);
    pool.commit();
    file.resize(0);
    storage.room = 0;
    other.write(new Uint8Array(1000 * 4096).fill(2), 0);
    file.write(long.fill(3), 0);
    storage.room = 0;
    pool.commit();
    assert.deepEqual(contents(file), long);
    file.resize(0);
    pool.commit();
    assert.equal(file.length, 8192 + 2 ** 20);
    assert.equal(file.length, file.handle.getSize());
    // What no commit wrote goes at the next opening, where the log is of another file by then.
    storage.room = Infinity;
    file.write(long, 0);
    file.resize(0);
    pool.commit();
    other.write(new Uint8Array(1), 0);
    pool.close();
    pool = await PrivateFiles.open('full', sealed);
    assert.equal(pool.named.get('/a.db-journal').length, 8192 + 2 ** 20);
    pool.close();
    pools.delete('full');
  }
  // A shared database that has no place is not kept in part, whatever else is.
  const shared = new SharedFiles(await PrivateFiles.open('full', sealed), {databases: ['/s.db'], most: 2 ** 26}), db = shared.create('/s.db', 'file');
  db.write(new Uint8Array(2 ** 20).fill(1), 0);
  shared.commit();
  const other = shared.create('/other', 'file');
  storage.room = 100_000;
  db.write(new Uint8Array(4 * 2 ** 20).fill(2), 0);
  assert.throws(() => db.flush(), isFull);
  other.write(new Uint8Array(10), 0);
  other.flush();
  shared.store.close();
  storage.room = Infinity;
  const pool = await PrivateFiles.open('full', sealed);
  assert.deepEqual(contents(pool.named.get('/s.db')), new Uint8Array(2 ** 20).fill(1));
  pool.close();
  pools.delete('full');
  storage.exact = false;
}

async function refusals() {
  const refused = async (name, how, words) => {
    await assert.rejects(PrivateFiles.open(name, how), error => error.message.includes(words) || assert.fail(error.message));
    for (const file of pools.get(name)?.values() ?? []) assert(!file.held, 'a refused opening holds a file');
  };
  await refused('sealed', {}, '32 bytes');
  await refused('sealed', {key: new Uint8Array(32), module}, 'another key');
  await refused('sealed', {key: new Uint8Array(3), module}, '32 bytes');
  (await PrivateFiles.open('unmarked', sealed)).close();
  pools.get('unmarked').get('pool').bytes = new Uint8Array();
  await refused('unmarked', sealed, 'no mark of a key');
  for (held_name of ['InvalidStateError', 'NoModificationAllowedError']) {
    const pool = await PrivateFiles.open('sealed', sealed);
    await assert.rejects(PrivateFiles.open('sealed', sealed), /open in another tab/);
    await assert.rejects(PrivateFiles.open('sealed', {...sealed, wait: 60}), /open in another tab/);
    // One that is let go in time is waited for.
    const next = PrivateFiles.open('sealed', {...sealed, wait: 60_000});
    setTimeout(() => pool.close(), 60);
    (await next).close();
  }
}

/** A changed byte, and a block put in another's place, is an I/O error. */
async function tampering() {
  const pool = await PrivateFiles.open('tampered', sealed), a = pool.create('/a-long-name', 'file'), b = pool.create('/b', 'file');
  const words = new TextEncoder().encode('secret words '.repeat(1000));
  for (const file of [a, b]) file.write(words, 0);
  pool.commit();
  for (const {bytes} of pools.get('tampered').values()) assert(!Buffer.from(bytes).includes('secret') && !Buffer.from(bytes).includes('long-name'));
  const whole = a.handle.file.bytes, start = 8192, block = 4096 + 40;
  const refused = (what, bytes) => {
    a.handle.file.bytes = bytes;
    pool.forget(a);
    assert.throws(() => contents(a), {errno: 29}, what);
  };
  for (let at = start; at < a.kept; at += 97) refused(`byte ${at}`, whole.map((byte, i) => i === at ? byte ^ 1 : byte));
  refused('a block moved', written(whole, whole.subarray(start + block, start + 2 * block), start));
  refused('a block of another file', written(whole, b.handle.file.bytes.subarray(start, start + block), start));
  a.handle.file.bytes = whole;
  pool.forget(a);
  assert.deepEqual(contents(a), words);
  pool.close();
}

/** What a child is refused, and links and modes that outlive the page. Each commit tells how long it took. */
async function kept() {
  const took = [], host = new Host(), files = await PrivateFiles.open('kept', {...sealed, measure: what => { took.push(what); }});
  host.mount('/data', files);
  host.making = 0o600;
  host.make('/data/file', 'file');
  host.make('/data/link', 'link').bytes.write(Buffer.from('file'), 0);
  files.chmod(host.found('/data/file').bytes, 0o640);
  assert.equal(host.resolve('/data', 'link'), '/data/file');
  assert.equal(host.resolve('/data', 'link', false), '/data/link');
  host.make('/data/loop', 'link').bytes.write(Buffer.from('/data/loop'), 0);
  assert.throws(() => host.resolve('/', 'data/loop'));
  const before = took.length;
  files.commit();
  files.commit();
  assert.equal(took.length, before + 1);
  assert(took.every(({kind, at, ms, bytes}) => kind === 'commit' && at <= Date.now() && ms >= 0 && bytes > 0));
  files.close();
  const again = new Host(), opened = await PrivateFiles.open('kept', sealed);
  again.mount('/data', opened);
  assert.equal(again.found('/data/file').mode, 0o640);
  assert.equal(again.resolve('/data', 'link'), '/data/file');
  opened.close();
}

function mounts() {
  const host = new Host();
  assert.throws(() => host.mount('/', {list: () => []}), /directory of their own/);
}

/** What ends at a mark is read as an end once, and what comes after it is there. */
function marks() {
  const {stdin} = new Host(), into = new Uint8Array(8);
  const said = () => Buffer.from(into.subarray(0, stdin.read(into))).toString();
  stdin.opened();
  stdin.push(Buffer.from('one'));
  stdin.mark();
  stdin.push(Buffer.from('two'));
  assert.deepEqual([said(), said(), said(), stdin.readable()], ['one', '', 'two', false]);
  // A read that fills its first buffer to the byte leaves the end for the next.
  stdin.push(Buffer.from('12345678'));
  stdin.mark();
  assert.deepEqual([said(), stdin.read(into, 8), said(), stdin.readable()], ['12345678', 0, '', false]);
}

const echo = (_, stream) => {
  stream.opened();
  return {write: bytes => { setTimeout(() => stream.push(bytes), 5); }, close() {}};
};
// A server that hangs up on what is no request, and says what it was sent.
const plain = (url, stream) => {
  stream.opened();
  return {write: bytes => {
    const first = Buffer.from(bytes).toString().split('\r\n');
    if (/^GET /.test(first[0])) stream.push(Buffer.from(`HTTP/1.1 200 OK\r\nContent-Length: ${first[0].length}\r\n\r\n${first[0]}`));
    else stream.fail(bytes[0] === 22 ? 'a TLS hello' : 'in the clear');
  }, close() {}};
};
const ways = {'192.0.2.1:7': echo, '192.0.2.2:443': plain, 'far.example:443': plain, 'plain.example:80': plain, 'silent.example:7': () => ({write() {}, close() {}})};
const tcp = (url, stream) => {
  const way = ways[url.slice(4)];
  if (!way) throw new Error('no way there');
  return way(url, stream);
};
// The page's TLS: a request comes in the clear.
const tls = (url, stream) => {
  let asked = '';
  stream.opened();
  return {write: bytes => {
    asked += Buffer.from(bytes);
    if (asked.endsWith('xsent')) stream.push(Buffer.from(`HTTP/1.1 200 OK\r\nContent-Length: ${url.length}\r\n\r\n${url}`));
  }, close() {}};
};
const ends = [];
/** How many workers ran a second program. */
let again = 0;
/** Node's worker, as a browser's is. */
const inWorker = text => {
  let programs = 0;
  const worker = new Worker(`const {parentPort} = require('node:worker_threads'); globalThis.postMessage = what => parentPort.postMessage(what);
    parentPort.on('message', data => globalThis.onmessage({data}));${text}`, {eval: true});
  const one = {postMessage: what => { if (++programs === 2) again++; worker.postMessage(what); }, terminate: () => worker.terminate()};
  worker.on('message', data => one.onmessage({data}));
  worker.on('error', error => one.onerror(error));
  return one;
};
/** Whether the programs of the hosts that are made now have a worker each. */
let workers = false;
/** The worker of an agent, which the page runs elsewhere: it answers each request it reads, and prints on another stream. */
const away = ({args, policies, terminal}) => args[2] === 'worker' && (({said}) => ({input: bytes => {
  const {id, code} = JSON.parse(Buffer.from(bytes).toString()), mark = kind => `\0\0cosmic agent worker: ${kind} ${id}\0\0`;
  const parts = [() => said(2, Buffer.from(`${mark('start')}${JSON.stringify(args)} ${terminal} ${policies.map(text => new Policy(text).calls.length)} ${code}${mark('end')}`)),
    () => said(1, Buffer.from(JSON.stringify({id, ok: true}) + '\n'))];
  // Either may come first.
  if (id % 2) parts.reverse();
  parts[0]();
  setTimeout(parts[1], 20);
}, end: () => {}, kill: () => { ends.push('worker'); }}));
const seen = {wss: url => ({write() {}, close: () => { ends.push(url.replace(/=.*#/, '#')); }}), // it never opens
  ended: (_, stream) => { stream.opened(); stream.push(Buffer.from(ends.join(' '))); return {write() {}, close() {}}; }};
/** The host of cmd/page, given `more` options, with all that program asks for. */
function hosted(said, {env, ...more}) {
  ends.length = 0;
  const host = new Host({workers, away, schemes: {echo, tcp, tls, ...seen}, env,
    out: (fd, bytes) => fd === 1 && said.push(bytes), ...more});
  setTimeout(() => host.stdin.push(Buffer.from('late')), 300);
  return host;
}
const output = visit => cases.works + `echo hello\ntcp by address\nhttps tls:far.example:443\n` +
  'refused Connection refused true\nsilent timeout\n' +
  'tailnet.control: no attempt reached the server (https: tailnet.control: the WebSocket: wss://silent.example/ts2021: timed out)\n' +
  'public_only far.example:7: opts.public_only does not work in a web page, which resolves names itself\n' +
  'tls 192.0.2.2:443: Connection reset by peer\npin http: cannot connect: far.example:443: Connection reset by peer\n' +
  'plain GET /x HTTP/1.1\n' + [1, 2].map(i => `worker true ["/bin/page","agent","worker","--modules","none"] false,false,false  print(${i})\n`).join('') +
  `ended wss://silent.example/ts2021?X-Tailscale-Handshake#tailscale-control-protocol worker\nheld true ["/bin/page","agent","worker","--modules","none"] false,false,false 0 print(1)\n` +
  cases.keeps.replace(/(visits) 1|(volume) x|(encrypted) y/g, (_, visits, volume, safe) => visits ? `visits ${visit}` : volume ? `volume ${'x'.repeat(visit)}` : `${safe} ${'y'.repeat(visit)}`);

/** The program in `folder` loads from an address, whole but for a part that is cut short there, which is left to be loaded again. */
async function loads(folder, database) {
  const server = createServer((asked, answer) => {
    if (!existsSync(folder + asked.url)) return answer.writeHead(404).end();
    const body = readFileSync(folder + asked.url), cut = server.cuts && asked.url === '/program/1.wasm';
    answer.writeHead(200, {'Content-Type': asked.url.endsWith('.wasm') ? 'application/wasm' : 'application/json'});
    answer.end(cut ? body.subarray(1) : body);
  });
  await new Promise(done => server.listen(0, '127.0.0.1', done));
  try {
    const url = `http://127.0.0.1:${server.address().port}`, whole = await loadProgram(url), into = Buffer.alloc(database.length);
    assert(whole.module instanceof WebAssembly.Module);
    await whole.rest;
    assert.equal(whole.bytes.read(into, 0), database.length);
    assert(into.equals(database));
    server.cuts = true;
    const cut = await loadProgram(url);
    await cut.rest;
    assert.deepEqual(Object.keys(cut.bytes.parts).map(Number), Object.keys(whole.bytes.parts).map(Number).filter(at => at !== 1));
    await assert.rejects(loadProgram(`${url}/none`));
  } finally { server.close(); server.closeAllConnections(); }
}

/** A program laid out in parts runs on the bare core, in the directory PWD names. */
async function parts() {
  const folder = mkdtempSync(`${tmpdir()}/host-check-`);
  try {
    // The program is its core with the database in memory and a record of where (internal/build/wasm_program.tl): with none there it is bare.
    const bytes = readFileSync(program), whole = await WebAssembly.compile(bytes), none = {};
    for (const {module, name} of WebAssembly.Module.imports(whole)) (none[module] ??= {})[name] = () => 0;
    const {memory, cosmic_wasm_program: {value: at}} = new WebAssembly.Instance(whole, none).exports, record = Buffer.from(memory.buffer, at, 8);
    writeFileSync(`${folder}/program.db`, new Uint8Array(memory.buffer, record.readUInt32LE(0), record.readUInt32LE(4)));
    bytes.fill(0, bytes.lastIndexOf(record), bytes.lastIndexOf(record) + 8);
    writeFileSync(`${folder}/core.wasm`, bytes);
    // Any pages may lead.
    const database = readFileSync(`${folder}/program.db`), index = {size: database.length, page: 4096, per: 64, start: 1, first: [9, 0, 3]};
    const laid = Buffer.alloc(database.length);
    partPlaces(index).forEach((place, page) => database.copy(laid, place * 4096, page * 4096, (page + 1) * 4096));
    mkdirSync(`${folder}/program`);
    for (let at = 0; at * 64 * 4096 < laid.length; at++) writeFileSync(`${folder}/program/${at}.wasm`, laid.subarray(at * 64 * 4096, (at + 1) * 64 * 4096));
    writeFileSync(`${folder}/program/index.json`, JSON.stringify(index));
    const bare = await WebAssembly.compile(bytes);
    await loads(folder, database);
    const run = async (env, missing, words = [], beside) => {
      const said = [], blobs = [];
      for (let at = 0; at * index.per * index.page < index.size; at++) if (at !== missing) blobs[at] = new Uint8Array(readFileSync(`${folder}/program/${at}.wasm`));
      const bytes = new PartedBytes({...index, url: 'none'}, blobs, text => said.push(Buffer.from(text)));
      const host = hosted(said, {args: ['page', '--database', '/bin/page', ...words], env, files: {'/bin/page': bytes}});
      host.parents('/data/');
      host.stdin.opened();
      setTimeout(() => host.stdin.end(), 300);
      beside?.(host, said);
      const status = await host.run(bare);
      return [status, Buffer.concat(said).toString()];
    };
    const passes = async (word, beside) => assert.deepEqual(await run({PWD: '/data'}, undefined, [word], beside), [0, cases[word]]);
    assert.deepEqual(await run({PWD: '/data'}), [7, output(1)]);
    assert.deepEqual(await run({PWD: '/none'}), [7, output(1)]);
    await passes('family');
    await passes('files');
    await passes('log');
    // A program is told of the files that change, whoever writes them: at last the page, as another host's worker does.
    const files = new SharedFiles(await PrivateFiles.open('watched', sealed), {databases: ['/shared.db']});
    files.create('/shared.db', 'file');
    const writes = (host, said) => Buffer.concat(said).includes('the page writes') ? SharedBytes.from(host.shared.nodes.get('/shared/shared.db').bytes.message, () => true).write(Buffer.from('x'), 0) : setTimeout(writes, 50, host, said);
    assert.deepEqual(await run({PWD: '/tmp'}, undefined, ['watches'], (host, said) => { host.mount('/shared', files); writes(host, said); }), [0, cases.watches]);
    files.remove(files.list()[0].bytes, '/shared.db');
    files.close();
    await passes('pipes');
    // A program serves files, which another uses.
    await passes('directories');
    // One under a new root reaches what it has mounted, and no more.
    await passes('rooted');
    await passes('rooted twice');
    await passes('names of sockets');
    if (Host.PAUSES || workers) {
      let locks = 0, reading = true;
      const watches = (host, said) => { const process = Host.prototype.process; host.process = function (what) { if (reading &&= !Buffer.concat(said).includes('read')) locks += what.startsWith('lock:'); return process.call(this, what); }; };
      await passes('readers', watches);
      // 200 reads one after another take the lock once.
      if (workers) assert(locks < 60, `${locks} calls for locks`);
      await passes('halves');
    }
    if (Host.PAUSES || workers) await passes('turns');
    let page = '', ended = false;
    assert.throws(() => new Host().connect(49152, {}), {errno: 14});
    // The page's own request, once the program has printed that it waits for one.
    const asks = (host, said) => {
      if (!Buffer.concat(said).includes('the page is next')) return setTimeout(asks, 10, host, said);
      const conn = host.connect(49152, {push: bytes => { page += Buffer.from(bytes); }, end: () => { ended = true; conn.close(); }});
      conn.write(Buffer.from('GET /page HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'));
    };
    await passes('serve', asks);
    await passes('programs');
    assert.match(page, /^HTTP\/1\.1 200 OK\r\n[^]*GET \/page from 127\.0\.0\.1$/);
    assert(ended, 'the server closed what the page asked by');
    const [, held] = await run({PWD: '/data'}, undefined, ['held'], host => {
      host.schemes.tcp = Object.assign((_, stream, held) => { assert(held); stream.opened(); return {write() {}, close() {}}; }, {direct: true});
    });
    assert.equal(held, cases.held);
    const [status, said] = await run({}, 0);
    assert.equal(status, 2);
    assert.match(said, /^a part of cosmic did not load \(none\/0\.wasm\)/);
    if (workers) await saves(bare, database);
  } finally {
    rmSync(folder, {recursive: true});
  }
}

/** What is said of a stream that failed names its address, and not a WebSocket's subprotocols, where a token is. */
function hides() {
  const said = [], host = new Host({schemes: {wss: (_, stream) => { stream.fail('refused'); return {}; }}, out: (_, bytes) => said.push(bytes)});
  host.openUrl('wss://relay.example/?a=b#plain,token.secret');
  assert.equal(Buffer.concat(said).toString(), 'wss://relay.example/: refused\n');
}

/** A program that waits for room, with no end, goes on once the stream has sent its bytes, of which nothing tells. */
async function drains() {
  const host = new Host(), memory = new WebAssembly.Memory({initial: 1}), view = new DataView(memory.buffer);
  let room = false;
  host.memory = memory;
  host.descriptors.set(9, {kind: 'stream', open: true, failed: 0, readable: () => false, writable: () => room});
  // One descriptor, at 64, that waits for POLL_OUT of host.mjs.
  view.setUint32(0, 64, true); view.setUint32(4, 1, true); view.setBigInt64(8, -1n, true);
  view.setInt32(64, 9, true); view.setInt16(68, 2, true);
  setTimeout(() => { room = true; }, 30);
  const woke = await Promise.race([host.wait(0).then(() => true), new Promise(done => setTimeout(done, 5000, false))]);
  assert(woke, 'a wait for room does not end');
}

/** A policy reads a host as the browser does, and leaves out what it does not know. */
function policies() {
  const reaches = (connect, url, direct = true) => {
    const at = [], scheme = url.slice(0, url.indexOf(':')), policy = new Policy(JSON.stringify({connect}));
    const host = new Host({policies: [policy], schemes: {[scheme]: Object.assign((to, _, held) => { at.push(to, held); return {}; }, {direct})}});
    try { host.openUrl(url); } catch (error) { return error.errno; }
    return at;
  };
  assert.deepEqual(reaches(['a.example:443'], 'tls:A.example.:443'), ['tls:a.example:443', true]);
  assert.deepEqual(reaches(['*:*'], 'wss://a.example/x?y=z#one,two'), ['wss://a.example/x?y=z#one,two', true]);
  assert.deepEqual(reaches(['[::1]:80'], 'tcp:[0:0::1]:80'), ['tcp:[::1]:80', true]);
  assert.deepEqual(reaches(['100.101.1.2:*'], 'tcp:0x64.0x65.1.2:22'), ['tcp:100.101.1.2:22', true]);
  const names = connect => {
    let named;
    const host = new Host({policies: [new Policy(JSON.stringify({connect}))], schemes: {tls: Object.assign((...given) => { named = given[3]; return {}; }, {direct: true})}});
    host.openUrl('tls:nas:443');
    return named;
  };
  assert.deepEqual([['*:443'], ['nas:443'], ['*:*', 'nas:*'], ['*:*', 'nas:80']].map(names), [false, true, true, false], 'whether a grant names the host');
  for (const url of ['tls:a.example:80', 'tls:b.a.example:443', 'tls:b.example:443', 'ws://a.example', 'tcp:a.example:443:443', 'tls:a.example:443/', 'tls:a.example:443@b.example:443',
    'tls:b.example/@a.example:443', 'wss://me@a.example', 'unix:/a.example:443', 'exec:1:a', 'listen:127.0.0.1:80:1', 'a.example:443', ''])
    assert.equal(reaches(['a.example:443'], url), 2, url);
  for (const url of ['tcp:127.0.0.1:80', 'tcp:0x7f000001:80', 'tcp:localhost:80', 'tcp:a.localhost:80', 'tcp:localhost.:80', 'tcp:localhost..:80', 'ws://localhost../', 'tcp:[::1]:80', 'tcp:2130706433:80', 'tcp:192.0.2.1:80', 'ws://[::1]/']) assert.equal(reaches(['*:*'], url), 2, url);
  assert.equal(reaches(['a.example:443'], 'tls:a.example:443', false), 2, 'a scheme that may lead elsewhere');
  for (const wrong of ['', 'null', '{"more":[]}', '{"calls":["jit"]}', '{"paths":[{"path":"x","letters":"r"}]}', '{"paths":[{"path":"/x","letters":"u"}]}', '{"caps":[{"path":"/x"}]}',
    ...['/x/', '/x//y', '/x/./y', '/x/../y', '/..', '//x'].map(path => JSON.stringify({caps: [{path, letters: 'r'}]}))])
    assert.throws(() => new Policy(wrong), Error, wrong);
  // What is mounted is given, and the server is told the parts before the program says anything.
  const mounted = (mounts, url, more = []) => {
    const at = [], policies = [new Policy(JSON.stringify({mounts})), ...more], scheme = url.slice(0, url.indexOf(':'));
    const host = new Host({policies, schemes: {[scheme]: (to, stream, held) => { at.push(to, held); stream.opened(); return {write: bytes => at.push(Buffer.from(bytes).toString('latin1'))}; }}});
    try { host.openUrl(url).write(Buffer.from('said')); } catch (error) { return error.errno; }
    return at;
  };
  assert.deepEqual(mounted(['tcp:Notes.example:564\n/'], 'tcp:notes.example:564'), ['tcp:notes.example:564', false, 'said']);
  assert.deepEqual(mounted(['wss://a.example/files?key=1\n/b', 'wss://a.example/files?key=1\n/c d'], 'wss://a.example/files?key=1'), ['wss://a.example/files?key=1', false, '\xff\xff\xff\xffonly\x07\0\0\0/b\0/c d', 'said']);
  for (const url of ['tcp:notes.example:565', 'tcp:127.0.0.1:564', 'tls:notes.example:564', 'unix:/srv/notes.sock', 'exec:1:a', 'notes.example:564', '']) assert.equal(mounted(['tcp:notes.example:564\n/'], url), 2, url);
  assert.equal(mounted(['tcp:notes.example:564\n/'], 'tcp:notes.example:564', [new Policy('{}')]), 2, 'each policy gives it');
  assert.equal(mounted([], 'accept:80'), 6, 'no listener');
  const disk = new Policy('{"paths":[{"path":"/d/a.db","letters":"d"}],"mounts":[]}');
  assert(['', '-wal', '-journal', '-shm', '-lock-7-open'].every(end => disk.gives('/d/a.db' + end, 'rwc') && disk.changes('/d/a.db' + end)) && !disk.gives('/d/a.db', 'x') && !disk.gives('/d/a.db-other', 'r') && !disk.gives('/d/a.db-lock-7/x', 'r') && !disk.gives('/d', 'r'));
  const over = new Policy('{"paths":[{"path":"/a","letters":"rwxc"},{"path":"/a/b","letters":""},{"path":"/a/b/c","letters":"r"}]}');
  assert(over.gives('/a/bc', 'rwxc') && !over.gives('/a/b', 'r') && !over.gives('/a/b/d', 'r') && over.gives('/a/b/c/d', 'r') && !over.gives('/a/b/c', 'w') && !over.changes('/a/b') && over.changes('/a/d', true) && !over.changes('/a/b/c', true));
  const one = new Policy('{"paths":[{"path":"/a","letters":"rwc"},{"path":"/a/b","letters":"x"}],"caps":[{"path":"/a/c/d","letters":"r"}]}');
  assert(one.gives('/a', 'rw') && one.gives('/a/b/e', 'rwxc') && !one.gives('/ab', 'r') && !one.gives('/a/c/d/e', 'w') && one.gives('/a/c/e', 'w'));
  assert(new Policy('{"paths":[{"path":"/","letters":"r"},{"path":"/.a/..b","letters":"r"}]}').gives('/x', 'r'));
  assert(one.changes('/a/f') && !one.changes('/a') && !one.changes('/a/c') && !one.changes('/a/c/d') && one.changes('/a/b') && one.changes('/a/b/e'));
}

/** Calls that no libc makes: each is refused, or does no more than it may. */
async function calls() {
  const box = new Host({files: {'/secret': new Uint8Array(4)}, policies: [new Policy('{"paths":[{"path":"/data/box","letters":"rwc"},{"path":"/up","letters":"rwc"}]}')]});
  const pool = await PrivateFiles.open('calls', sealed);
  box.mount('/data/box', pool);
  box.parents('/up/a/mount/');
  box.mount('/up/a/mount', {list: () => []});
  box.memory = {buffer: new ArrayBuffer(1 << 16)};
  const calls = box.calls(), view = new DataView(box.memory.buffer);
  const put = (text, at) => { new Uint8Array(box.memory.buffer).set(Buffer.from(text), at); return Buffer.byteLength(text); };
  const open = (path, how, rights) => {
    const errno = calls.path_open(box.root, 1, 0, put(path, 0), how, rights, 0n, 0, 4096);
    return errno ? -errno : view.getUint32(4096, true);
  };
  assert.equal(open('secret', 0, 2n), -2);
  const mine = open('data/box/mine', 1, (1n << 29n) - 1n);
  // What a directory lists is what a walk of all the files finds in it, whatever came and went.
  const lists = path => box.children(path).map(([name]) => name).sort(), under = path => path === '/' ? '/' : path + '/';
  const walked = path => [...box.nodes.keys()].filter(at => at !== '/' && at.startsWith(under(path)) && !at.includes('/', under(path).length)).map(at => at.slice(under(path).length)).sort();
  for (const name of ['one', 'two', 'three/four']) { box.parents('/list/' + name); box.nodes.set('/list/' + name, box.node('file', null, box.store('/list').store)); }
  assert.deepEqual(lists('/list'), ['one', 'three', 'two']);
  for (const gone of ['/list/one', '/list/one', '/list/three/four', '/list/three', '/list/none']) box.nodes.delete(gone);
  assert.deepEqual(lists('/list'), ['two']);
  assert.deepEqual(lists('/list/three'), []);
  for (const path of ['/', '/list', '/data', '/data/box', '/up', '/up/a']) assert.deepEqual(lists(path), walked(path), path);
  view.setUint32(8192, 100, true);
  view.setUint32(8196, 8, true);
  for (const at of [-8192n, -1n, 1n << 60n]) {
    assert.equal(calls.fd_pwrite(mine, 8192, 1, at, 4096), 28);
    assert.equal(calls.fd_pread(mine, 8192, 1, at, 4096), 28);
    assert.equal(calls.fd_filestat_set_size(mine, at), 28);
    assert.equal(calls.fd_allocate(mine, at, 1n), 28);
    assert.equal(calls.fd_allocate(mine, 1n, at), 28);
  }
  assert.equal(calls.fd_pwrite(mine, 8192, 1, 0n, 4096), 0);
  const none = open('secret', 0, 0n);
  assert.equal(open(`dev/process/lock:${none}:r:0:0`, 0, 2n), -2);
  assert.equal(open(`dev/process/flock:${none}:w:0:0`, 0, 2n), -2);
  assert(open(`dev/process/lock:${mine}:w:0:0`, 0, 2n) > 0);
  const reads = open('data/box/mine', 0, 2n);
  assert.equal(open(`dev/process/lock:${reads}:w:0:0`, 0, 2n), -8);
  assert(open(`dev/process/flock:${reads}:w:0:0`, 0, 2n) > 0);
  assert.equal(open('dev/process/kill:1:x', 0, 2n), -28);
  assert.equal(calls.fd_readdir(open('data/box', 0, 0n), 8192, 100, -1n, 4096), 28);
  assert(open('dev/process/making:x', 0, 2n) > 0);
  assert(open('data/box/odd', 1, 64n) > 0);
  assert.equal(box.nodes.get('/data/box/odd').mode, 0);
  assert.equal(calls.path_rename(box.root, 0, put('up/a', 0), box.root, 100, put('up/b', 100)), 28);
  box.lock(box.nodes.get('/secret'), box.pid, 'w', 0, 1);
  box.over({code: 0, signal: -1});
  assert.deepEqual(box.nodes.get('/secret').locks, [], 'a lock ends with its process');
  pool.close();
}

/** A built program waits, reads a stream and keeps its files from one run to the next. */
async function programs() {
  const compiled = await WebAssembly.compile(readFileSync(program));
  // The last has its volume in bytes that programs of other workers can share.
  for (const visit of [1, 2, 3]) {
    const said = [], host = hosted(said, {args: ['page'], files: {'/bin/page': Buffer.from('SQLite format 3\0')}});
    const files = await PrivateFiles.open('program', sealed);
    host.mount('/data', visit === 3 ? new SharedFiles(files, {databases: ['/home.db']}) : files);
    const status = await host.run(compiled);
    files.close();
    assert.equal(Buffer.concat(said).toString(), output(visit));
    assert.equal(status, 7);
  }
}

/** A program reads and writes files that its page answers later, in any coroutine and beneath C. Node pauses one
 *  from 24 on: all else here runs as in a browser that cannot. */
async function offered() {
  const said = [], told = [];
  let word = 'late';
  const late = (url, stream) => {
    let unsent = 0;
    setTimeout(() => {
      if (url.startsWith('late:gone')) return stream.fail('it is gone');
      stream.opened();
      if (url === 'late:never?r') return void setTimeout(() => stream.host.guards(2), 5);
      if (url === 'late:news?r') return void setTimeout(() => stream.push(Buffer.from('came')), 50);
      if (url.endsWith('?r')) setTimeout(() => { stream.push(Buffer.from(word)); stream.end(); }, 5);
    }, 5);
    return {unsent: () => unsent, close() {}, write(bytes) {
      unsent++;
      setTimeout(() => { if (`${Buffer.from(bytes)}` === 'no') return stream.fail('not that'); word += ` ${Buffer.from(bytes)}`; unsent--; stream.host.shared.changed(); }, 5);
    }};
  };
  const host = new Host({workers, args: ['page', 'offered'], schemes: {late}, out: (fd, bytes) => (fd === 1 ? said : told).push(bytes)});
  for (const name of ['word', 'gone', 'never']) host.offer(`/offered/${name}`, `late:${name}`);
  host.offer('/offered/news', 'late:news', true); host.offer_numbers('/offered/ports', 'late:ports');
  assert.equal(await host.run(await WebAssembly.compile(readFileSync(program))), 0, Buffer.concat(told).toString());
  assert.equal(Buffer.concat(said).toString(), 'offered late\nwritten late twice\nrefused true\ngone true\nbeneath C: late twice\nport late twice, 0 listed, none past the last: true\nlingers as a fifo\nnothing yet true\nnews came\nothers ran true\ncut short true by 2, then late twice\n');
  assert.equal(Buffer.concat(told).toString(), '/offered/word: not that\n/offered/gone: it is gone\n');
}

/** A program has the Unix sockets that the page offers, also as files, and a write to a service ends when its bytes are gone. */
async function sockets() {
  const said = [], told = [], opened = [];
  // `echo` says hello and ends, unless a program only writes, and `broken` breaks off after a part.
  const talks = (url, stream) => {
    opened.push(url);
    setTimeout(() => {
      stream.opened();
      if (url.startsWith('talks:broken')) { stream.push(Buffer.from('part')); setTimeout(() => stream.fail('it is gone'), 10); }
      else if (!url.endsWith('?w')) { stream.push(Buffer.from('hello')); stream.end(); }
    }, 5);
    return {write(bytes) { told.push(`${Buffer.from(bytes)}`); }, close() {}, unsent: () => 0};
  };
  const host = new Host({workers, args: ['page', 'sockets'], schemes: {talks}, out: (fd, bytes) => said.push(bytes)});
  for (const name of ['echo', 'broken']) host.offer_socket(`/run/${name}.sock`, `talks:${name}`);
  // As in a browser, what was sent is gone a little later, with no event.
  class Silent {
    static OPEN = 1;
    readyState = 1; gone = 0;
    constructor() { setTimeout(() => this.onopen(), 5); }
    get bufferedAmount() { return performance.now() < this.gone ? 1 : 0; }
    send(bytes) { this.gone = performance.now() + 5; told.push(`silent ${Buffer.from(bytes)}`); }
    close() {}
  }
  const before = [globalThis.WebSocket, globalThis.location];
  Object.assign(globalThis, {WebSocket: Silent, location: {href: 'http://localhost:8100/worker.js'}});
  try {
    offerServices(host, ['silent']);
    assert.equal(await host.run(await WebAssembly.compile(readFileSync(program))), 0, Buffer.concat(said).toString());
  } finally { [globalThis.WebSocket, globalThis.location] = before; }
  assert.equal(Buffer.concat(said).toString(), 'a file of the kind socket, socket\necho hello\na link hello, hello\nread as a file hello\nnone there ENOENT\nbeneath hello\nwritten as a file true\n' +
    'unix:/run/broken.sock: it is gone\nbroken off part, then ECONNRESET\nsent true\n');
  assert.deepEqual(opened.map(url => url.replace(/\?.*$/, '')), [...Array(6).fill('talks:echo'), 'talks:broken']);
  assert.ok(told.includes('more') && told.includes('silent word'), told.join());
}

/** A program has the services of the page's host in /srv, and so at /n. Here each leads to a port of the page. */
async function services() {
  const said = [], opened = [];
  class Host_ {
    static OPEN = 1;
    bufferedAmount = 0;
    constructor(url) {
      Object.assign(this, {url, readyState: 0}); opened.push(url);
      const stream = {opened() {}, push: bytes => this.onmessage({data: bytes.slice().buffer}), end: () => this.close(), fail: () => this.close()};
      setTimeout(() => { this.readyState = 1; this.to = host.connect(564, stream); this.onopen(); }, 5);
    }
    send(bytes) { this.to.write(bytes); }
    close() { if (this.readyState === 3) return; this.readyState = 3; this.to?.close(); setTimeout(() => this.onclose({wasClean: true}), 5); }
  }
  const host = new Host({workers, args: ['page', 'services'], out: (_, bytes) => said.push(bytes)});
  const before = [globalThis.WebSocket, globalThis.location];
  Object.assign(globalThis, {WebSocket: Host_, location: {href: 'http://localhost:8100/worker.js'}});
  try {
    offerServices(host, ['old']);
    offerServices(host, ['my notes', 'other']);
    assert.equal(await host.run(await WebAssembly.compile(readFileSync(program))), 0, Buffer.concat(said).toString());
    assert.equal(Buffer.concat(said).toString(), 'services my notes, other\nread body 300000\n');
    assert.deepEqual(opened, ['ws://localhost:8100/services/my%20notes']);
  } finally { [globalThis.WebSocket, globalThis.location] = before; }
}

/** A program mounts files at a `wss:` address, for which it uses a WebSocket of the browser. Here that leads to a port of the page. */
async function websocket() {
  const said = [], opened = [];
  const host = new Host({workers, args: ['page', 'websocket'], out: (_, bytes) => said.push(bytes), schemes: {wss: (url, stream) => { opened.push(url); const to = host.connect(564, stream); stream.opened(); return to; }}});
  assert.equal(await host.run(await WebAssembly.compile(readFileSync(program))), 0, Buffer.concat(said).toString());
  assert.equal(Buffer.concat(said).toString(), 'mounted body 300000\n');
  assert.deepEqual(opened, ['wss://far.example/files']);
}

/** A program that computes ends by a signal, where it has a worker, and the host tells how long it took. */
async function computes() {
  const said = [], took = [], host = new Host({workers: inWorker, args: ['page', 'computes'], measure: what => { took.push(what); }, out: (_, bytes) => { said.push(bytes); setTimeout(() => host.stop(2), 20); }});
  await host.run(await WebAssembly.compile(readFileSync(program)));
  assert.equal(host.stopped.signal, 2);
  assert.equal(Buffer.concat(said).toString(), 'computes\n');
  const [load, whole] = took;
  assert.deepEqual([took.length, load.kind, whole.kind, whole.code, whole.signal, whole.args], [2, 'load', 'program', -1, 2, ['page', 'computes']]);
  assert(load.at === whole.at && load.ms > 0 && whole.ms >= load.ms + 20 && whole.calls > 1 && whole.idle < whole.ms, JSON.stringify(took));
}

/** One that crashes is told of too. */
async function crashes() {
  const took = [], host = new Host({workers: () => { const one = {terminate() {}, postMessage: () => setTimeout(() => one.onmessage({data: {error: 'trap'}}))}; return one; }, args: ['page'], measure: what => { took.push(what); }});
  await assert.rejects(host.run(module), /trap/);
  assert.deepEqual(took.map(({kind, code, signal}) => [kind, code, signal]), [['program', -1, 6]]);
}

/** A program that has a disk goes on after a stop at any call of the storage, or after the storage was full, with all that it had written as it
 *  last waited. */
async function disks() {
  const compiled = await WebAssembly.compile(readFileSync(program)), stops = 40;
  let last = 0, rounds = 0;
  pools.delete('disk');
  state = 7;
  for (let i = 0; i < stops; i++) {
    const disk = await Disk.open('disk'), said = [];
    const full = i % 4 === 3;
    if (full) storage.room = random(1_500_000); else storage.calls = random(90);
    let kept = last;
    const host = new Host({workers: inWorker, args: ['page', 'disk', '60'], out: (fd, bytes) => { said.push(bytes); if (fd === 1 && !storage.stopped) kept = Math.max(kept, ...Array.from(Buffer.from(bytes).toString().matchAll(/did (\d+)\n/g), ([, n]) => Number(n))); }});
    host.mount('/disk', disk);
    host.stdin.opened(); host.stdin.end();
    const code = await host.run(compiled).catch(error => { if (!storage.stopped) throw error; }), text = Buffer.concat(said).toString(), had = text.match(/^had (\d+)$/m)?.[1];
    if (!storage.stopped && !full) assert.equal(code, 0, text);
    assert(had !== undefined || storage.stopped || full, `stop ${i}: ${text}`);
    if (had !== undefined) { rounds++; assert(Number(had) >= last, `stop ${i}: ${last} was written, and ${had} is there`); }
    last = kept;
    if (storage.stopped || full) afterStop(i % 2 === 1); else { storage.calls = Infinity; disk.close(); }
  }
  assert(rounds > stops / 3 && last > 2 * stops, `${rounds} starts, ${last} written`);
  await assert.rejects((async () => { const one = await Disk.open('disk'); try { await Disk.open('disk'); } finally { one.close(); } })(), /open in another tab/);
  console.log(`host_check: a disk had ${last} writes over ${stops} stops`);
  pools.delete('disk');
}

/** A machine that one page saves goes on in the next, where that has the same program, files and policy and wants it, and once. `compiled` is the bare core, and `database` the program. */
async function saves(compiled, database) {
  // One program computes, and each save here waits that long for it.
  Host.SAVE_MS = 500;
  const said = [];
  const held = () => [new Policy('{"paths":[{"path":"/","letters":"rwxc"}]}')];
  const page = async (word = 'saved', policies = []) => {
    const files = await PrivateFiles.open('saved', sealed), beside = await PrivateFiles.open('beside', sealed), host = new Host({workers: inWorker, args: ['page', '--database', '/bin/page', word], files: {'/bin/page': new Uint8Array(database)}, schemes: {tcp: (_, stream) => { stream.opened(); return {write() {}, close() {}}; }}, policies, out: (_, bytes) => said.push(bytes)});
    host.mount('/data', files); host.mount('/beside', beside);
    return {files, beside, host, close() { files.close(); beside.close(); }};
  };
  const until = async what => { while (!Buffer.concat(said).includes(what)) await new Promise(done => setTimeout(done, 5)); };
  const start = async ({room = Infinity, word, policies} = {}) => {
    said.length = 0; pools.delete('saved'); pools.delete('beside');
    const {files, host, close} = await page(word, policies);
    assert.equal(await host.save(files), false, 'nothing runs yet');
    const ends = host.run(compiled);
    await until(word ? 'naps\n' : 'saves\n');
    policies?.[0].connect.push('granted.example:7');
    storage.room = room;
    assert.equal(await host.save(files, () => ({word: 'noted'})), room === Infinity);
    storage.room = Infinity;
    assert.equal(await ends, -1);
    close();
  };
  await start({room: 2 ** 20});
  await start();
  const {files, host, close} = await page(), resumed = host.resume(files, compiled);
  host.stdin.push(Buffer.from('early'));
  assert.deepEqual(await resumed, {note: {word: 'noted'}});
  assert.equal(await host.run(compiled), 0);
  assert.equal(Buffer.concat(said).toString(), cases.saved);
  assert.equal(await files.takes(), null, 'an image that was taken is there again');
  close();
  {
    await start({word: 'naps', policies: held()});
    const policies = held(), {files, host, close} = await page('naps', policies);
    assert.deepEqual(await host.resume(files, compiled), {note: {word: 'noted'}});
    // The page may grant more by the one that it gave.
    assert.equal(host.policies[0], policies[0]);
    assert.deepEqual(policies[0].connect, ['granted.example:7']);
    assert.equal(await host.run(compiled), 0);
    assert.equal(Buffer.concat(said).toString(), 'naps\nslept it all true\n');
    close();
  }
  {
    const rooted = () => [new Policy('{"paths":[{"path":"/","letters":"rwxc"}],"mounts":["tcp:notes.example:564\\n/drawer"]}')];
    await start({word: 'goes on held', policies: rooted()});
    const {files, host, close} = await page('goes on held', rooted());
    assert.deepEqual(await host.resume(files, compiled), {note: {word: 'noted'}});
    assert.equal(await host.run(compiled), 0);
    assert.equal(Buffer.concat(said).toString(), 'naps\nits own listener\nconnect EACCES\n');
    close();
  }
  // What another page wrote since, there or in the other pool, a page that does not want it or grants something else, and one that was changed, or cut short.
  for (const [what, wants, does, policies] of [['written beside', () => true, ({beside, host}) => { host.make('/beside/new', 'file').bytes.write(Buffer.from('x'), 0); beside.commit(); }], ['granted', () => true, () => {}, held()],
    ['written', () => true, ({files, host}) => { host.make('/data/new', 'file').bytes.write(Buffer.from('x'), 0); files.commit(); }], ['wanted', ({word}) => word !== 'noted', () => {}],
    ['changed', () => true, ({files}) => { const one = new Uint8Array(1); files.image.read(one, {at: 5000}); files.image.write(one.map(byte => byte ^ 1), {at: 5000}); }],
    ['cut short', () => true, ({files}) => { const size = new Uint8Array(new Float64Array([2 ** 20]).buffer); files.image.write(size, {at: 16}); files.image.truncate(2 ** 20 + 48); }]]) {
    await start();
    const next = await page('saved', policies);
    does(next);
    assert.equal(await next.host.resume(next.files, compiled, wants), null, what);
    assert.equal(next.files.image.getSize(), 0, what);
    next.close();
  }
}

/** While a program asks without rest, the page has its turns, and one that a call of it wakes goes on at once. */
async function serves() {
  const host = new Host({workers: inWorker}), {shared} = host;
  let asked = 0, woken, turns = 0;
  shared.seats.add(() => { if (++asked === 100) host.changed(); return true; });
  new Promise(done => { host.wake = done; }).then(() => { woken = asked; });
  const ticks = setInterval(() => { turns++; }, 1);
  // As a program's worker tells its host, where the host does not look.
  const {port1, port2} = new MessageChannel();
  port1.on('message', () => { if (!Atomics.load(shared.flags, 1)) shared.serve(); port2.postMessage(0); });
  port2.postMessage(0);
  await new Promise(done => setTimeout(done, 200));
  port1.close();
  clearInterval(ticks);
  shared.seats.clear();
  assert.equal(woken, 100);
  // One for each 4 ms, on a machine that does nothing else.
  assert(asked > 1000 && turns > 5, `${asked} calls and ${turns} turns`);
}

/** A signal that comes as a program becomes another ends it. */
async function becomes() {
  const host = new Host();
  Object.assign(host, {request: () => ({module: {}}), become: () => assert.fail('the program goes on'),
    instance: async () => { host.stop(9); host.process('exec').read(new Uint8Array(1)); }});
  assert.deepEqual(await host.live(), {code: -1, signal: 9});
}

/** What a Blob held is gone once it is cut to nothing, whether it was read before or not, and what is cut in part stays. */
function blobs() {
  // What a worker has to read a Blob at once, which Node has not.
  globalThis.FileReaderSync = class { readAsArrayBuffer(blob) { return blob.whole.slice().buffer; } };
  const whole = Buffer.from('SECRET'), into = Buffer.alloc(9);
  for (const [read, size, then] of [[true, 0, '\0\0\0\0\0x'], [false, 0, '\0\0\0\0\0x'], [true, 2, 'SE\0\0\0x'], [false, 2, 'SE\0\0\0x']]) {
    const bytes = new BlobBytes({size: whole.length, whole: new Uint8Array(whole)});
    if (read) assert.equal(into.toString('latin1', 0, bytes.read(into, 0)), 'SECRET');
    bytes.resize(size); bytes.write(Buffer.from('x'), 5);
    assert.equal(into.toString('latin1', 0, bytes.read(into, 0)), then, `read ${read}, cut to ${size}`);
  }
  // Those that are read in order come more and more at once, each with its own bytes, and one that changed stays as it is.
  const {Blob} = globalThis, row = [];
  let readings = 0;
  globalThis.Blob = class { constructor(parts) { this.whole = new Uint8Array(Buffer.concat(parts.map(one => one.whole))); } };
  const {readAsArrayBuffer} = FileReaderSync.prototype;
  FileReaderSync.prototype.readAsArrayBuffer = blob => { readings++; return readAsArrayBuffer(blob); };
  const all = Array.from({length: 100}, (_, i) => new BlobBytes({size: `${i}`.length, whole: new Uint8Array(Buffer.from(`${i}`))}, row));
  all[50].write(Buffer.from('x'), 0); readings = 0;
  all.forEach((bytes, i) => assert.equal(into.toString('latin1', 0, bytes.read(into, 0)), i === 50 ? 'x0' : `${i}`));
  assert.ok(readings < 12, `${readings} readings of 100 files`);
  globalThis.Blob = Blob; delete globalThis.FileReaderSync;
}

/** What a worker of `shares` runs: it counts in a database, as SQLite locks one, and asks the holder for what it needs. */
const counting = `
import {parentPort, workerData} from 'node:worker_threads';
const {SharedBytes, locked} = await import(workerData.host), {messages, pid, turns, answers} = workerData;
const asks = file => what => { const before = Atomics.load(answers, pid); parentPort.postMessage({file, what}); Atomics.wait(answers, pid, before); return Atomics.load(answers, 8 + pid) === 1; };
const [db, journal] = messages.map((message, file) => SharedBytes.from(message, asks(file)));
const lock = (kind, start, end) => { for (;;) try { return db.locks(pid, list => locked(list, pid, kind, start, end)); } catch (error) { if (error.errno !== 6) throw error; Atomics.wait(answers, 0, 0, .2); } };
const bytes = new Uint8Array(8192), count = new DataView(bytes.buffer), P = 0x40000000;
for (let i = 0; i < turns; i++) {
  lock('w', P, P + 512);
  db.read(bytes, 0); journal.write(bytes, 0);
  count.setUint32(0, count.getUint32(0) + 1);
  db.write(bytes, 0); db.write(bytes, 100000 + 8192 * (i % 20)); journal.write(bytes, 8192 * (i % 9)); journal.resize(0);
  if (i % 40 === 0) db.flush(pid);
  if (i % 40 === 20) { lock('u', P, P + 512); db.flush(pid); }
  lock('u', P, P + 512);
}
parentPort.postMessage({});`;
/** Workers that write one database at a time lose nothing, the storage has it whole at each commit, and one that is ended
 *  leaves no lock. */
async function shares() {
  pools.clear();
  const open = async () => new SharedFiles(await PrivateFiles.open('shared', sealed), {databases: ['/a.db'], most: 2 ** 28});
  let files = await open();
  const first = new Uint8Array(300000).map((_, i) => i % 251).fill(0, 0, 4);
  files.create('/a.db', 'file', 0o600).write(first, 0);
  files.create('/other', 'file').write(Buffer.from('other'), 0);
  files.close();
  files = await open();
  const found = new Map(files.list().map(file => [file.path, file.bytes])), db = found.get('/a.db'), journal = files.create('/a.db-journal', 'file');
  assert.equal(Buffer.from(contents(found.get('/other'))).toString(), 'other');
  const answers = new Int32Array(new SharedArrayBuffer(64)), url = new URL(`data:text/javascript,${encodeURIComponent(counting)}`);
  const start = (pid, turns) => {
    const worker = new Worker(url, {workerData: {host: new URL('./host.mjs', import.meta.url).href, messages: [db.message, journal.message], pid, turns, answers}});
    const done = new Promise((resolve, reject) => {
      worker.on('error', reject);
      worker.on('message', ({file, what}) => {
        if (!what) return resolve();
        Atomics.store(answers, 8 + pid, [db, journal][file].answer(what) ? 1 : 0);
        Atomics.add(answers, pid, 1);
        Atomics.notify(answers, pid);
      });
    });
    return {worker, done};
  };
  let commits = 0;
  const timer = setInterval(() => { if (!files.commit().length) commits++; }, 2);
  await Promise.all([1, 2, 3].map(pid => start(pid, 400).done));
  // One that never ends, but for the page.
  const last = start(4, Infinity);
  await new Promise(done => setTimeout(done, 200));
  await last.worker.terminate();
  db.ended(4); journal.ended(4);
  clearInterval(timer);
  assert.ok(files.commit().length === 0 && commits > 0);
  const whole = contents(db), count = new DataView(whole.buffer).getUint32(0);
  assert.ok(count > 1200, `${count} turns`);
  assert.equal(whole[299999], first[299999]);
  files.close();
  files = await open();
  assert.deepEqual(contents(files.list().find(file => file.path === '/a.db').bytes), whole);
  files.close();
}
/** A shared database that is written whole, more than waits for a commit elsewhere, is at each stop as before or as after, and is
 *  there before its journal goes. */
async function sharesStops() {
  const open = async () => new SharedFiles(await PrivateFiles.open('stopped', sealed), {databases: ['/a.db'], most: 2 ** 28});
  const P = 0x40000000, size = 5 * 2 ** 20;
  for (const removes of [false, true]) {
    for (let calls = 0, done = false; !done; calls += 200 + random(900)) {
      pools.clear();
      let files = await open();
      const db = files.create('/a.db', 'file'), journal = files.create('/a.db-journal', 'file');
      db.write(new Uint8Array(size).fill(1), 0);
      journal.write(new Uint8Array(9000).fill(1), 0);
      files.commit();
      storage.calls = calls;
      try {
        if (removes) db.locks(7, list => locked(list, 7, 'w', P, P + 512));
        db.write(new Uint8Array(size).fill(2), 0);
        if (removes) files.remove(journal, '/a.db-journal'); else files.commit();
        done = true;
      } catch (error) { if (!storage.stopped) throw error; }
      afterStop(true);
      files = await open();
      const now = new Map(files.list().map(file => [file.path, contents(file.bytes)])), whole = now.get('/a.db');
      assert.ok(whole.length === size && whole.every(byte => byte === whole[0]), `a stop after ${calls} calls`);
      assert.ok(whole[0] === 2 || (!done && now.get('/a.db-journal')?.length === 9000), `the journal went first, after ${calls} calls`);
      files.close();
    }
  }
  // A program that writes holds up a sync of another, not its own, and so does one that is ended as it changes the locks; a database with another name is kept, and so are the locks' files.
  pools.clear();
  let files = await open();
  const db = files.create('/a.db', 'file');
  assert.ok(files.create('/a.db-lock-9', 'file').message);
  assert.ok(!files.create('/b.db', 'file').message);
  db.locks(7, list => locked(list, 7, 'w', P, P + 512));
  db.write(Buffer.from('one'), 0);
  assert.throws(() => db.flush(8), error => error.errno === 10);
  assert.ok(!db.answer({flush: 8}) && db.answer({flush: 7}));
  db.ended(7);
  db.words[3] = 6;
  assert.ok(!db.answer({flush: 8}));
  db.ended(5);
  db.ended(6);
  assert.ok(db.answer({flush: 8}));
  files.move(db, '/a.db', '/moved.db');
  db.write(Buffer.from('two'), 0);
  db.flush(8);
  files.store.close();
  files = await open();
  assert.equal(Buffer.from(contents(files.list().find(file => file.path === '/moved.db').bytes)).toString(), 'two');
  files.close();
}

await shares();
await sharesStops();
/** What a program asks by https of a page, whose `fetch` is not Cloudflare's: Node's is as a browser's, but for a redirect that it
 *  does not follow, of which a browser says nothing. */
async function asks() {
  const asked = [], server = createServer(async (request, answer) => {
    const parts = [];
    for await (const part of request) parts.push(part);
    const {method, url, headers} = request, body = Buffer.concat(parts);
    asked.push([method, url, headers['x-key'] ?? null, headers.accept]);
    if (url === '/led') return answer.writeHead(302, {location: '/there?a'}).end();
    if (url === '/packed') {
      const packed = deflateSync('unpacked'.repeat(100));
      return answer.writeHead(200, {'content-encoding': 'deflate', 'content-length': packed.length}).end(packed);
    }
    answer.writeHead(200, {'content-type': 'text/plain'}).end(method === 'POST' ? body : url);
  }).listen(0, '127.0.0.1');
  await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  const tls = fetching(async (url, how) => {
    assert(how.credentials === 'omit' && how.cache === 'no-store' && !how.headers?.has('user-agent') && !(how.body instanceof ReadableStream));
    if (url.endsWith('/closed')) throw new TypeError('Failed to fetch');
    const got = await fetch(url.replace('https://a.example:443', base), how);
    return how.redirect === 'manual' && got.status === 302 ? {type: 'opaqueredirect', status: 0, headers: new Headers(), body: null} : got;
  });
  const run = async (text, policies = []) => {
    const said = [], host = new Host({schemes: {tls}, policies, out: (_, bytes) => said.push(bytes)}), stream = host.openUrl('tls:a.example:443');
    stream.write(Buffer.from(text));
    for (let i = 0; !stream.ended; i++) { assert(i < 10000, 'no answer'); await new Promise(done => setTimeout(done, 1)); }
    if (stream.failed) return Buffer.concat(said).toString();
    const into = new Uint8Array(1 << 21);
    return Buffer.from(into.subarray(0, stream.read(into))).toString();
  };
  try {
    const long = 'x'.repeat(1_000_000), head = 'User-Agent: cosmic\r\nX-Key: secret\r\n';
    assert((await run(`POST /echo HTTP/1.1\r\n${head}Content-Length: ${long.length}\r\n\r\n${long}`)).endsWith('\r\n\r\n' + long), 'a body of a known length');
    assert.match(await run(`POST /echo HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\none\r\n3\r\ntwo\r\n0\r\n\r\n`), /^HTTP\/1\.1 200 OK\r\n[^]*\r\n\r\nonetwo$/);
    const packed = await run('GET /packed HTTP/1.1\r\n\r\n');
    assert(packed.endsWith('\r\n\r\n' + 'unpacked'.repeat(100)) && !/content-(encoding|length)/.test(packed), packed);
    asked.length = 0;
    // The program follows it by itself, and says then what it sends there.
    assert.equal(await run('GET /led HTTP/1.1\r\nUser-Agent: cosmic\r\nAccept: a/b\r\n\r\n'), `HTTP/1.1 302 Found\r\nconnection: close\r\ncontent-length: 0\r\nlocation: ${base}/there?a\r\n\r\n`);
    assert.deepEqual(asked, [['GET', '/led', null, 'a/b'], ['GET', '/led', null, 'a/b'], ['GET', '/there?a', null, 'a/b']]);
    asked.length = 0;
    assert.match(await run('POST /led HTTP/1.1\r\nContent-Length: 1\r\n\r\nx'), /^tls:a\.example:443: it leads this request elsewhere/);
    assert.match(await run(`GET /led HTTP/1.1\r\n${head}\r\n`), /it leads this request elsewhere/);
    assert.match(await run('GET /led HTTP/1.1\r\n\r\n', [new Policy(JSON.stringify({connect: ['a.example:443']}))]), /it leads this request elsewhere/);
    assert.deepEqual(asked.map(([method, url]) => method + url), ['POST/led', 'GET/led', 'GET/led'], 'one with a key is led nowhere, nor is a program that is held');
    assert.match(await run('GET /closed HTTP/1.1\r\n\r\n'), /does not let other pages read it \(CORS\): Failed to fetch/);
  } finally { server.close(); }
}

/** The file of the keys. */
async function keysOfHosts() {
  const HOST = 'api.example.com', KEY = 'sk-secret';
  const keys = await Keys.open('keys');
  await assert.rejects(keys.keep(HOST, 'a key\n'), error => /visible ASCII/.test(error.message) && !error.message.includes('a key\n'));
  for (const wrong of [`https://${HOST}`, `${HOST}/v1`, '']) await assert.rejects(keys.keep(wrong, KEY));
  await assert.rejects(keys.keep(HOST, undefined), /visible ASCII/);
  await keys.keep(`${HOST.toUpperCase()}:443`, KEY);
  const text = async () => single.get('keys').text(), lock = new Uint8Array(32).fill(5);
  assert.equal(await text(), JSON.stringify({[HOST]: KEY}));
  const locked = await Keys.open('keys', {key: lock});
  assert(!(await text()).includes('secret') && lock.every(byte => byte === 5), 'a plain file is encrypted as it is opened with a key');
  await assert.rejects(keys.keep('a.example', 'k'), /encrypted, and no key was given/, 'one opened before that writes no plain file over it');
  const beside = await Keys.open('keys', {key: lock});
  await Promise.all([locked.keep('a.example', 'k'), beside.keep('b.example', 'k')]);
  await locked.keep('a.example', null);
  assert.deepEqual((await Keys.open('keys', {key: lock})).hosts(), [HOST, 'b.example']);
  await assert.rejects(Keys.open('keys'), /encrypted, and no key was given/);
  await assert.rejects(Keys.open('keys', {key: new Uint8Array(32)}), /encrypted with another key/);
  single.set('other', new Blob([KEY]));
  await assert.rejects(Keys.open('other'), error => error.message === 'other is no file of keys');
}

/** The machine that puts the keys into requests, and signs a person in: which request gets a key, what is stored of a sign-in, and what the page does itself. */
async function signs() {
  const HOST = 'api.example.com', KEY = 'sk-secret', reached = [], posted = [], compiled = await WebAssembly.compile(readFileSync(program));
  single.delete('signs');
  const keys = await Keys.open('signs');
  await keys.keep(HOST, KEY);
  const service = {name: 'Service', host: 'api.service.example', code: 'https://id.service.example/code', token: 'https://id.service.example/token', how: 'Open the app Service.', drops: ['x-dropped']};
  let answer = {error: 'authorization_pending'};
  const faults = [], options = {module: compiled, cosmic: Buffer.from('SQLite format 3\0'), args: ['page', 'machine'], services: [service], fault: why => faults.push(why),
    reach: async (given, how) => { const url = new URL(given).href; posted.push(`${url} ${Buffer.from(how.body)}`); return Response.json(url === service.code ? {device_code: 'dc-secret', user_code: 'AB-1', verification_uri: 'u'} : answer); }};
  const signer = new Signer({...options, keys}), reach = async (url, how) => { reached.push([url, Object.fromEntries(how.headers), how.redirect]); return new Response('fine'); }, signed = signer.signed(reach);
  const sent = async (headers, url = `https://${HOST}:443/v1`, more) => { reached.length = 0; const got = await signed(url, {method: 'GET', headers: new Headers(headers), redirect: 'manual', ...more}); return reached[0] ?? [got.status, await got.json()]; };
  const name = `key:${HOST}`, basic = password => `Basic ${btoa(`a.person@mail.example:${password}`)}`;
  assert.deepEqual([(await sent({'x-other': name}))[1], signer.host], [{'x-other': name}, null], 'a request with no such header needs no machine');
  for (const [header, given, wanted] of [['authorization', `Bearer ${name}`, `Bearer ${KEY}`], ['authorization', name, KEY], ['x-api-key', name, KEY], ['x-goog-api-key', name, KEY],
    ['authorization', basic(name), basic(KEY)], ['authorization', `Basic ${btoa(name + ':')}`, `Basic ${btoa(KEY + ':')}`], ['authorization', `Bearer ${name.toUpperCase()}`, `Bearer ${KEY}`], ['authorization', `Bearer ${name}x`, null], ['authorization', `Bearer a ${name}`, null], ['authorization', 'Bearer key:other.example', null],
    ['authorization', 'Basic !', null], ['user-agent', name, null]]) assert.equal((await sent({[header]: given}))[1][header], wanted ?? given, `${header}: ${given}`);
  assert.deepEqual((await sent({authorization: `Bearer ${name}`}, 'https://other.example/'))[1], {authorization: `Bearer ${name}`}, 'a key goes to its own host alone');
  await keys.keep(HOST, 'sk-other');
  assert.deepEqual(await sent({authorization: name}), [`https://${HOST}:443/v1`, {authorization: 'sk-other'}, 'manual'], 'the machine hears of a new key');
  await keys.keep(HOST, null);
  await assert.rejects(sent({authorization: name}), /there is no key for api\.example\.com/);
  // A program's own request, through its host, which is told why there is no answer.
  const said = [], stream = new Host({schemes: {tls: fetching(signed)}, out: (_, bytes) => said.push(bytes)}).openUrl('tls:none.example:443');
  stream.write(Buffer.from('GET /v1 HTTP/1.1\r\nAuthorization: Bearer key:none.example\r\n\r\n'));
  for (let i = 0; !stream.ended; i++) { assert(i < 10000, 'no answer'); await new Promise(done => setTimeout(done, 1)); }
  assert.match(Buffer.concat(said).toString(), /there is no key for none\.example/);

  // A sign-in: the program gets names, and the file gets the token.
  const its = {authorization: `Bearer key:${service.host}`, 'x-dropped': '1'}, at = `https://${service.host}/me`, form = (url, body) => sent({}, url, {method: 'POST', body: Buffer.from(body)});
  assert.deepEqual(await sent(its, at), [at, {}, 'follow'], 'a read goes with no name');
  assert.deepEqual(await sent(its, at, {method: 'POST'}), [401, {message: 'You are not signed in to Service. Open the app Service.'}]);
  for (const url of [service.code, 'https://id.service.example/x/%2e%2e/code']) assert.equal((await form(url, 'client_id=me'))[1].device_code, 'code:AB-1');
  const asks = () => form(service.token, 'grant_type=x&device_code=code%3AAB-1&client_id=me');
  assert.deepEqual(await asks(), [400, {error: 'authorization_pending'}]);
  answer = {access_token: 'token-1', refresh_token: 'refresh-1', expires_in: 200};
  const [status, got] = await asks();
  assert.deepEqual([status, got.access_token, posted.at(-1)], [200, `key:${service.host}`, `${service.token} grant_type=x&device_code=dc-secret&client_id=me`]);
  assert.equal((await Keys.open('signs')).all.get(service.host), 'token-1', 'the token is stored before the program goes on');
  // Another page goes on with what is stored, and renews a token that ends soon, once.
  const next = new Signer({...options, keys: await Keys.open('signs')}), again = next.signed(reach);
  answer = {access_token: 'token-2', refresh_token: 'refresh-2', expires_in: 3600};
  reached.length = posted.length = 0;
  await Promise.all([1, 2].map(() => again(at, {headers: new Headers(its)})));
  assert.deepEqual([reached.map(([, headers]) => headers.authorization), posted], [['Bearer token-2', 'Bearer token-2'], [`${service.token} grant_type=refresh_token&refresh_token=refresh-1&client_id=me`]]);
  const state = next.keys.all.get(Signer.name(service.host));
  assert.equal((await Keys.open('signs')).all.get(service.host), 'token-2');
  assert.equal((await (await again(service.code, {method: 'post', headers: new Headers(), body: 'client_id=me'})).json()).device_code, 'code:AB-1', 'a method that the browser corrects');
  // Another tab has a newer token, which a sign-in here leaves as it is.
  const beside = await Keys.open('signs');
  await again(at, {headers: new Headers(its)});
  await beside.changed(all => { all.set(service.host, 'token-9'); all.set(Signer.name(service.host), 'newer'); return true; });
  await again(service.code, {method: 'POST', headers: new Headers(), body: 'client_id=me'});
  await beside.changed(() => false);
  assert.deepEqual([beside.all.get(service.host), beside.all.get(Signer.name(service.host))], ['token-9', 'newer']);
  await beside.changed(all => { all.set(service.host, 'token-2'); all.set(Signer.name(service.host), state); return true; });
  await next.keys.changed(() => false);
  // A token that cannot be stored is not one that the program has.
  const {write} = Keys.prototype;
  Keys.prototype.write = async () => { throw new Error('full'); };
  answer = {access_token: 'token-3'};
  const ask = (url, body) => again(url, {method: 'POST', headers: new Headers(), body});
  await assert.rejects(ask(service.code, 'client_id=me'), /the sign-in to api\.service\.example is not stored: full/);
  Keys.prototype.write = write;
  // The machine of the keys ends, and the next request starts another one.
  next.host.stdin.end();
  while (next.host) await new Promise(done => setTimeout(done, 1));
  reached.length = 0;
  await again(at, {headers: new Headers(its)});
  assert.equal(reached[0][1].authorization, 'Bearer token-2');
  await next.rests();
  assert.deepEqual(faults, []);
  for (const one of [signer, next]) one.host.stdin.end();
}

/** A lock that a program keeps between two reads goes back to the host once another wants to write, or writes with no lock. */
function leases() {
  const host = new Host({files: {'/db': new Uint8Array(100)}}), node = host.nodes.get('/db'), words = host.leases = new Int32Array(16), P = 0x40000000;
  const [IDLE, TAKEN, WANTED] = [1, 2, 3], owners = () => node.locks.map(lock => lock.owner), other = 7;
  const fd = host.descriptor({kind: 'file', node, path: '/db', at: 0, rights: 0x1fffffffn});
  const reads = () => { host.lock(node, host.pid, 'r', P + 2, P + 512); return host.lease(fd); };
  const writes = () => host.lock(node, other, 'w', P + 2, P + 512);
  assert.throws(() => host.lease(fd), {errno: 28}, 'a lease of no lock');
  const at = reads();
  assert.equal(words[at], IDLE);
  // Another reader, and the one who is about to write, leave it.
  host.lock(node, other, 'r', P + 2, P + 512);
  host.lock(node, other, 'w', P, P + 2);
  assert.equal(words[at], IDLE);
  writes();
  assert.deepEqual([words[at], [...new Set(owners())]], [0, [other]]);
  host.unlock(node, lock => lock.owner === other);
  // One that reads meanwhile keeps its lock until it has read.
  words[reads()] = TAKEN;
  assert.throws(writes, {errno: 6});
  assert.equal(words[at], WANTED);
  assert.throws(writes, {errno: 6});
  host.lock(node, host.pid, 'u', 0, Infinity);
  assert.equal(words[at], 0);
  writes();
  host.unlock(node, lock => lock.owner === other);
  // One that ends its read just as the host looks.
  words[reads()] = TAKEN;
  const swap = Atomics.compareExchange;
  Atomics.compareExchange = (all, i, from, to) => { const was = swap(all, i, from, to); if (from === IDLE && was === TAKEN) swap(all, i, TAKEN, IDLE); return was; };
  try { writes(); } finally { Atomics.compareExchange = swap; }
  assert.deepEqual([words[at], [...new Set(owners())]], [0, [other]]);
  host.unlock(node, lock => lock.owner === other);
  // A write past the locks, and a close.
  host.memory = new WebAssembly.Memory({initial: 1});
  reads();
  assert.equal(host.calls().fd_filestat_set_size(fd, 50n), 0);
  assert.deepEqual([words[at], owners()], [0, []]);
  reads();
  host.release(fd);
  assert.deepEqual([words[at], owners(), node.leases.size], [0, [], 0]);
}

/** A program that a page starts by itself, as js/core.js does, has its sleep in C done when the call returns. */
function sleeps() {
  const host = new Host(), memory = host.memory = new WebAssembly.Memory({initial: 1}), view = new DataView(memory.buffer), began = performance.now();
  view.setUint32(16, 1, true); view.setBigUint64(24, 20000000n, true);
  assert.equal(host.calls().poll_oneoff(0, 64, 1, 128), 0);
  assert.ok(performance.now() - began >= 19 && view.getUint32(128, true) === 1);
}

sleeps();
leases();
await agrees();
await asks();
await keysOfHosts();
await fills();
await refusals();
await tampering();
await holds();
mounts();
marks();
hides();
await drains();
await serves();
await becomes();
policies();
blobs();
await calls();
await kept();
if (program) {
  await signs();
  for (workers of [false, inWorker]) {
    pools.delete('program');
    await programs();
    await parts();
    await websocket();
    await services();
    if (Host.PAUSES || workers) await offered(), await sockets(); else console.log('host_check: files that the page answers, and a wait in C for another program, were not tried in one worker: this Node cannot pause a program');
  }
  await computes();
  await crashes();
  await disks();
  assert(again > 0, 'no worker ran a second program');
}
for (let seed = 1; seed <= Number(runs); seed++) {
  try { await stops(seed); } catch (error) {
    console.error(`stops: seed ${seed}`);
    throw error;
  }
}
console.log(`host_check: PASS (files agree, workers share a database, refusals, changed bytes, ${program ? 'a program, ' : ''}${runs} runs of 4 stops)`);
