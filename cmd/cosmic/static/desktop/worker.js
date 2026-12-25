// Runs cosmic, away from the page's own thread, and passes its lines both ways.
import {Host, PartedBytes, PrivateFiles} from './host.mjs';

/** Takes the file `path` out of the program's memory. */
function taken(path) {
  const {bytes} = host.nodes.get(path) ?? {};
  if (!bytes) throw new Error('no such file: ' + path);
  host.nodes.delete(path);
  return new Blob([bytes.bytes.subarray(0, bytes.size)], {type: 'application/octet-stream'});
}
const encoder = new TextEncoder(), decoder = new TextDecoder();
let stream, left = '';
const waiting = [];
const say = message => self.postMessage(message);

function page(_url, opened) {
  stream = opened;
  queueMicrotask(() => {
    opened.opened();
    for (const line of waiting.splice(0)) opened.push(line);
  });
  const lines = new TextDecoder();
  return {
    write(bytes) {
      left += lines.decode(bytes, {stream: true});
      for (let at; (at = left.indexOf('\n')) >= 0; left = left.slice(at + 1)) {
        const said = JSON.parse(left.slice(0, at));
        // What it has for the page is a file, and the page gets a Blob.
        if (said.value?.file) said.value.blob = taken(said.value.file);
        say(said);
      }
    },
    close() {},
  };
}

/** Writes `text` in the file `name` of the directory `at`, whole once this ends. */
async function put(at, name, text) {
  const handle = await (await at.getFileHandle(name, {create: true})).createSyncAccessHandle();
  try { handle.truncate(0); if (handle.write(encoder.encode(text), {at: 0}) < text.length) throw new Error('there is no room'); handle.flush(); } finally { handle.close(); }
}
const pooled = async (pool, create = false) => (await navigator.storage.getDirectory()).getDirectoryHandle(pool, {create});

/** Makes the pool `pool`, whose files `key` opens, of those of the pool `from`, which has no key, where it is given. */
async function make({from, pool, key, lock}, module) {
  if (from) {
    const old = await PrivateFiles.open(from), list = old.list();
    let files;
    try {
      files = await PrivateFiles.open(pool, {key, module, spare: list.length + 1});
      for (const {path, kind, bytes} of list) {
        const to = files.create(path, kind), part = new Uint8Array(1 << 20);
        for (let at = 0, got; (got = bytes.read(part, at)) > 0; at += got) to.write(part.subarray(0, got), at);
        to.flush();
      }
    } finally { try { files?.close(); } finally { old.close(); } }
  }
  // Its key lies beside it, and then the word that it is whole: a page that finds that word takes this pool and erases
  // the other, and one that does not erases this.
  const at = await pooled(pool, true);
  await put(at, 'lock', JSON.stringify(lock)); await put(at, 'whole', 'yes');
}
/** Puts `lock` in the place of the one that the pool has. One of the two is whole at every moment, and the later one holds. */
async function relock({pool, lock}) {
  const at = await pooled(pool), before = [];
  for await (const [name] of at.entries()) if (/^lock\d*$/.test(name)) before.push(name);
  await put(at, 'lock' + (1 + before.reduce((most, name) => Math.max(most, Number(name.slice(4))), 0)), JSON.stringify(lock));
  // The key may lie open in the one before: it is written over, and then gone.
  for (const name of before) { await put(at, name, ' '.repeat(200)); await at.removeEntry(name); }
}

/** Puts `bytes`, those of a Blob, or a whole database that came in parts, in the program's memory as the file `path`. */
function give(path, bytes) {
  if (bytes instanceof Blob) bytes = new Uint8Array(new FileReaderSync().readAsArrayBuffer(bytes));
  if (bytes.index) {
    const parted = new PartedBytes(bytes.index, bytes.parts, text => say({event: 'log', text}));
    parted.read(bytes = new Uint8Array(parted.size), 0);
  }
  const made = host.store(path).store.create();
  Object.assign(made, {bytes, size: bytes.length});
  host.nodes.set(path, host.node('file', made, host.store(path).store));
}
let begin, database, host;
const begun = new Promise(done => { begin = done; });
self.onmessage = ({data}) => {
  if (data.module) return begin(data);
  if (data.do === 'relock') return void relock(data).then(() => say({id: data.id, ok: true}), error => say({id: data.id, error: String(error?.message ?? error)}));
  if (data.blob) return database?.take(data.part, data.blob);
  const {give: files, ...ask} = data;
  try { for (const [path, bytes] of Object.entries(files ?? {})) give(path, bytes); } catch (error) { return say({id: data.id, error: String(error?.message ?? error)}); }
  let line;
  // What cannot be written is one request that fails, and no end of the tab.
  try { line = encoder.encode(JSON.stringify(ask) + '\n'); } catch (error) { return say({id: data?.id, error: String(error?.message ?? error)}); }
  if (stream) stream.push(line); else waiting.push(line);
};

async function main() {
  const {ca, make: first, module, database: {index, parts}} = await begun;
  let {pool, key} = await begun;
  database = new PartedBytes(index, parts, text => say({event: 'log', text}));
  if (first) try { await make(first, module); } catch (error) {
    if (!first.from) throw error;
    say({event: 'unmade', from: first.from, why: String(error?.message ?? error)});
    pool = first.from; key = undefined;
  }
  const files = await PrivateFiles.open(pool, key ? {key, module} : undefined);
  host = new Host({args: ['cosmic', '--database', '/cosmic.db', 'desktop', '--node'], files: {'/cosmic.db': database}, env: {TAB_DATA: '/data', HOME: '/data', ...(ca ? {TAB_CA: ca} : {})}, schemes: {page},
    out: (_fd, bytes) => say({event: 'log', text: decoder.decode(bytes).trimEnd()})});
  await host.mount('/data', files);
  const status = await host.run(module);
  say({event: 'broken', why: `cosmic stopped (${status})`});
}
main().catch(error => say({event: 'broken', why: String(error?.message ?? error)}));
