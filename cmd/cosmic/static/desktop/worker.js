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

/** Puts every file of one pool in another, new one. */
async function move({from, from_key, pool, key, lock}, module) {
  const old = await PrivateFiles.open(from, from_key ? {key: from_key, module} : {}), list = old.list();
  const files = await PrivateFiles.open(pool, {...(key ? {key, module} : {}), spare: list.length + 1});
  for (const {path, kind, bytes} of list) {
    const to = files.create(path, kind), part = new Uint8Array(1 << 20);
    for (let at = 0, got; (got = bytes.read(part, at)) > 0; at += got) to.write(part.subarray(0, got), at);
    to.flush();
  }
  files.close(); old.close();
  // Its key, sealed by the passkey, lies beside it, and then the word that it is whole: a page that finds that word
  // takes this pool and erases the other, and one that does not erases this.
  const at = await (await navigator.storage.getDirectory()).getDirectoryHandle(pool);
  for (const [name, text] of [['lock', lock], ['whole', 'yes']]) {
    if (!text) continue;
    const handle = await (await at.getFileHandle(name, {create: true})).createSyncAccessHandle();
    handle.truncate(0); handle.write(encoder.encode(text), {at: 0}); handle.flush(); handle.close();
  }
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
  if (data.start || data.move) return begin(data);
  if (data.blob) return database?.take(data.part, data.blob);
  const {give: files, ...ask} = data;
  try { for (const [path, bytes] of Object.entries(files ?? {})) give(path, bytes); } catch (error) { return say({id: data.id, error: String(error?.message ?? error)}); }
  let line;
  // What cannot be written is one request that fails, and no end of the tab.
  try { line = encoder.encode(JSON.stringify(ask) + '\n'); } catch (error) { return say({id: data?.id, error: String(error?.message ?? error)}); }
  if (stream) stream.push(line); else waiting.push(line);
};

async function main() {
  const {pool, key, ca, store, move: change, module, database: {index, parts}} = await begun;
  if (change) {
    try { await move(change, module); say({moved: true}); } catch (error) { say({why: String(error?.message ?? error)}); }
    return;
  }
  database = new PartedBytes(index, parts, text => say({event: 'log', text}));
  const files = await PrivateFiles.open(pool, key ? {key, module} : undefined);
  host = new Host({args: ['cosmic', '--database', '/cosmic.db', 'desktop', '--node'], files: {'/cosmic.db': database}, env: {TAB_DATA: '/data', HOME: '/data', ...(ca ? {TAB_CA: ca} : {}), ...(store ? {TAB_STORE: store} : {})}, schemes: {page},
    out: (_fd, bytes) => say({event: 'log', text: decoder.decode(bytes).trimEnd()})});
  await host.mount('/data', files);
  const status = await host.run(module);
  say({event: 'broken', why: `cosmic stopped (${status})`});
}
main().catch(error => say({event: 'broken', why: String(error?.message ?? error)}));
