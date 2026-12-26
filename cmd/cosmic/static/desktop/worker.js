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

/** Makes the pool `pool`, whose files `key` opens. One that is for a desktop to come is not `whole` before that is there: see `called`. */
async function make(pool, key, whole) {
  // Its key lies beside it, with the file that is to hold the lock, and then the word that it is whole: a page that does not
  // find that word erases this and makes another.
  const at = await pooled(pool, true);
  await put(at, 'key', to64(key)); await put(at, 'lock', ''); if (whole) await put(at, 'whole', 'yes');
}
/** Notes the id of the desktop in the pool, which is whole. The word that says so is written once, as a desktop is erased without it. */
async function called({pool, name}) {
  const at = await pooled(pool);
  const said = await at.getFileHandle('whole').then(async file => (await file.getFile()).text(), () => '');
  await put(at, 'id', name); if (said !== 'yes') await put(at, 'whole', 'yes');
}
/** Writes `text` in the file `name` of the pool, where that is given, and then empties the file `other`: these are `key`, which holds the
 *  key as it is, and `lock`, which holds it sealed. One of them is whole at every moment. Gives why the other has not been emptied. */
async function relock({pool, name, text, other}) {
  const at = await pooled(pool);
  if (name) try { await put(at, name, text); } catch (error) { await blank(at, name).catch(() => {}); throw error; }
  return blank(at, other).then(() => '', error => String(error?.message ?? error));
}

const READ_MOST = 4 << 20;
/** `files`, paths and what each holds, with the bytes of each Blob. Small ones are read together, as each reading takes far longer than
 *  its bytes do. */
function* loaded(files) {
  let some = [], size = 0;
  const read = () => {
    const all = new Uint8Array(new FileReaderSync().readAsArrayBuffer(new Blob(some.map(([, blob]) => blob))));
    let at = 0;
    const out = some.map(([path, blob]) => [path, all.subarray(at, at += blob.size)]);
    some = []; size = 0;
    return out;
  };
  for (const [path, bytes] of files) {
    if (!(bytes instanceof Blob)) { yield [path, bytes]; continue; }
    if (some.length && size + bytes.size > READ_MOST) yield* read();
    some.push([path, bytes]); size += bytes.size;
  }
  if (some.length) yield* read();
}
/** Puts `bytes`, or a whole database that came in parts, in the program's memory as the file `path`. */
function give(path, bytes) {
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
  if (data.do === 'called') return void called(data).then(() => say({id: data.id, ok: true}), error => say({id: data.id, error: String(error?.message ?? error)}));
  if (data.blob) return database?.take(data.part, data.blob);
  const {give: files, ...ask} = data;
  try { for (const [path, bytes] of loaded(Object.entries(files ?? {}))) give(path, bytes); } catch (error) { return say({id: data.id, error: String(error?.message ?? error)}); }
  let line;
  // What cannot be written is one request that fails, and no end of the tab.
  try { line = encoder.encode(JSON.stringify(ask) + '\n'); } catch (error) { return say({id: data?.id, error: String(error?.message ?? error)}); }
  if (stream) stream.push(line); else waiting.push(line);
};

async function main() {
  const {pool, key, ca, store, make: first, module, database: {index, parts}} = await begun;
  database = new PartedBytes(index, parts, text => say({event: 'log', text}));
  if (first) await make(pool, key, first !== 'to come');
  // This page has the lock, so who has the files yet is the page before it, on its way out.
  const files = await PrivateFiles.open(pool, {key, module, wait: 10_000});
  host = new Host({args: ['cosmic', '--database', '/cosmic.db', 'desktop', '--node'], files: {'/cosmic.db': database}, env: {TAB_DATA: '/data', HOME: '/data', ...(ca ? {TAB_CA: ca} : {}), ...(store ? {TAB_STORE: store} : {})}, schemes: {page},
    out: (_fd, bytes) => say({event: 'log', text: decoder.decode(bytes).trimEnd()})});
  await host.mount('/data', files);
  const status = await host.run(module);
  say({event: 'broken', why: `cosmic stopped (${status})`});
}
main().catch(error => say({event: 'broken', why: String(error?.message ?? error)}));
