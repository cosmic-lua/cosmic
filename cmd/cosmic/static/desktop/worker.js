// Runs cosmic, away from the page's own thread, and passes its lines both ways.
import {Host, PartedBytes, PrivateFiles} from './host.mjs';

/** Takes the file `path` out of the program's memory. */
function taken(path) {
  const {bytes} = host.nodes.get(path) ?? {};
  if (!bytes) throw new Error('no such file: ' + path);
  host.nodes.delete(path);
  return new Blob([bytes.bytes.subarray(0, bytes.size)], {type: 'application/octet-stream'});
}
const to64 = bytes => btoa(String.fromCharCode(...bytes)), encoder = new TextEncoder(), decoder = new TextDecoder();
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

/** Does `work` with the file `name` of the directory `at`, which is on the disk once this ends. */
async function written(at, name, work) {
  const handle = await (await at.getFileHandle(name, {create: true})).createSyncAccessHandle();
  try { work(handle); handle.flush(); } finally { handle.close(); }
}
const put = (at, name, text) => written(at, name, handle => { handle.truncate(0); if (handle.write(encoder.encode(text), {at: 0}) < text.length) throw new Error('there is no room'); });
/** Empties the file `name`, and writes over what it had. */
const blank = (at, name) => written(at, name, handle => { handle.write(new Uint8Array(handle.getSize()), {at: 0}); handle.flush(); handle.truncate(0); });
const pooled = async (pool, create = false) => (await navigator.storage.getDirectory()).getDirectoryHandle(pool, {create});

/** Makes the pool `pool`, whose files `key` opens, of those of the pool `from`, which has no key, where it is given. */
async function make({from, pool, key}, module) {
  if (from) {
    const old = await PrivateFiles.open(from), list = old.list();
    let files;
    try {
      if (old.damaged.length) throw new Error('some of its files cannot be read');
      files = await PrivateFiles.open(pool, {key, module, spare: list.length + 1});
      for (const {path, kind, mode, bytes} of list) {
        const to = files.create(path, kind, mode), part = new Uint8Array(1 << 20);
        let at = 0;
        for (let got; (got = bytes.read(part, at)) > 0; at += got) to.write(part.subarray(0, got), at);
        if (at !== bytes.size) throw new Error('a file cannot be read to its end');
        to.flush();
      }
    } finally { try { files?.close(); } finally { old.close(); } }
  }
  // Its key lies beside it, with the file that is to hold the lock, and then the word that it is whole: a page that finds that
  // word takes this pool and erases the other, and one that does not erases this.
  const at = await pooled(pool, true);
  await put(at, 'key', to64(key)); await put(at, 'lock', ''); await put(at, 'whole', 'yes');
}
/** Writes `text` in the file `name` of the pool, where that is given, and then empties the file `other`: these are `key`, which holds the
 *  key as it is, and `lock`, which holds it sealed. One of them is whole at every moment. Gives why the other has not been emptied. */
async function relock({pool, name, text, other}) {
  const at = await pooled(pool);
  if (name) try { await put(at, name, text); } catch (error) { await blank(at, name).catch(() => {}); throw error; }
  return blank(at, other).then(() => '', error => String(error?.message ?? error));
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
  if (data.do === 'relock') return void relock(data).then(left => say({id: data.id, ok: true, value: {left}}), error => say({id: data.id, error: String(error?.message ?? error)}));
  if (data.blob) return database?.take(data.part, data.blob);
  const {give: files, ...ask} = data;
  try { for (const [path, bytes] of Object.entries(files ?? {})) give(path, bytes); } catch (error) { return say({id: data.id, error: String(error?.message ?? error)}); }
  let line;
  // What cannot be written is one request that fails, and no end of the tab.
  try { line = encoder.encode(JSON.stringify(ask) + '\n'); } catch (error) { return say({id: data?.id, error: String(error?.message ?? error)}); }
  if (stream) stream.push(line); else waiting.push(line);
};

async function main() {
  const {ca, store, make: first, module, database: {index, parts}} = await begun;
  let {pool, key} = await begun;
  database = new PartedBytes(index, parts, text => say({event: 'log', text}));
  if (first) try { await make(first, module); } catch (error) {
    if (!first.from) throw error;
    // It takes the room that the other needs, and must never pass for whole.
    await (await navigator.storage.getDirectory()).removeEntry(pool, {recursive: true}).catch(gone => { if (gone.name !== 'NotFoundError') throw gone; });
    say({event: 'unmade', from: first.from, why: String(error?.message ?? error)});
    pool = first.from; key = undefined;
  }
  const files = await PrivateFiles.open(pool, key ? {key, module} : undefined);
  host = new Host({args: ['cosmic', '--database', '/cosmic.db', 'desktop', '--node'], files: {'/cosmic.db': database}, env: {TAB_DATA: '/data', HOME: '/data', ...(ca ? {TAB_CA: ca} : {}), ...(store ? {TAB_STORE: store} : {})}, schemes: {page},
    out: (_fd, bytes) => say({event: 'log', text: decoder.decode(bytes).trimEnd()})});
  await host.mount('/data', files);
  const status = await host.run(module);
  say({event: 'broken', why: `cosmic stopped (${status})`});
}
main().catch(error => say({event: 'broken', why: String(error?.message ?? error)}));
