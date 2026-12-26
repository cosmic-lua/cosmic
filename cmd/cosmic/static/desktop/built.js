// Keeps on the disk what the person's builds left (kernel.js), so that a build after a reload goes on from there. It is a worker of its own,
// as that is hundreds of megabytes. The files lie in the directory of the store, sealed by a key that the store's key gives: `built` says what there
// is, and `built.N` holds the blocks of file N. While they change `built` is empty, so a write that was cut off leaves nothing, and the
// next build makes it again. The seal does not hide how long each file is and which blocks changed. Nor does it notice where all of an
// older state is put back, as with the store itself (`PrivateFiles` in host.mjs).
const BLOCK = 1 << 20, SEAL = 16, IV = 12, AT_ONCE = 8;
const encoder = new TextEncoder(), decoder = new TextDecoder();
/** `room` is what a write leaves free of what the browser gives this page: the person's own files go first. */
const ROOM = 1 << 30;
let directory, key, published;
/** What `built` says: of each file its path, size, mode, when it changed, its number, N, and of each block its nonce and its digest. */
let kept = null;

async function opened({pool, secret, published: path}) {
  published = path;
  directory = await (await navigator.storage.getDirectory()).getDirectoryHandle(pool);
  const all = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveKey']);
  key = await crypto.subtle.deriveKey({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(), info: encoder.encode('tab: what builds left, 1')}, all, {name: 'AES-GCM', length: 256}, false, ['encrypt', 'decrypt']);
}
const seal = (iv, bytes) => crypto.subtle.encrypt({name: 'AES-GCM', iv}, key, bytes), unseal = (iv, bytes) => crypto.subtle.decrypt({name: 'AES-GCM', iv}, key, bytes);
const fresh = () => crypto.getRandomValues(new Uint8Array(IV));
/** Does `work` with the file `name`, which is on the disk once this ends. */
async function using(name, work) {
  const handle = await (await directory.getFileHandle(name, {create: true})).createSyncAccessHandle();
  try { const got = await work(handle); handle.flush(); return got; } finally { handle.close(); }
}
function put(handle, bytes, at) { if (handle.write(bytes, {at}) !== bytes.byteLength) throw new Error('there is no room'); }
function take(handle, size, at) {
  const bytes = new Uint8Array(size);
  if (handle.read(bytes, {at}) !== size) throw new Error('a file is cut short');
  return bytes;
}

/** Gives `work` each number below `count`, some at once. Where one fails no other starts, and those at work end first. */
async function each(count, work) {
  let next = 0, failed = null;
  await Promise.all(Array.from({length: AT_ONCE}, async () => { while (next < count && !failed) try { await work(next++); } catch (error) { failed ??= error; } }));
  if (failed) throw failed;
}

/** The files `built.N`, each by its name, but for those in `but`. */
async function held(but = new Set()) {
  const all = [];
  for await (const [name, file] of directory.entries()) if (/^built\.\d+$/.test(name) && !but.has(name)) all.push([name, file]);
  return all;
}
/** Removes what is on the disk but for the files `but`. Nothing counts from here on, until `built` is written again. */
async function drop(but) {
  kept = null;
  await using('built', handle => handle.truncate(0));
  let wrong = null;
  for (const [name] of await held(but)) await directory.removeEntry(name).catch(error => { wrong ??= error; });
  if (wrong) throw wrong;
}

/** What the last write left, each a path, a Blob or null for a directory, a mode, when it changed and its number; or nothing. What
 *  another version of the page published is not in it: this one has its own. */
async function read() {
  const said = await using('built', async handle => {
    const size = handle.getSize();
    if (size === 0) return null;
    const all = take(handle, size, 0);
    return JSON.parse(decoder.decode(await unseal(all.subarray(0, IV), all.subarray(IV))));
  });
  if (!said) { await drop(); return []; }
  const files = [], ours = said.files.filter(({path}) => path !== published || said.by === import.meta.url);
  for (const {path, size, mode, at, ino, file, blocks} of ours) {
    const parts = [];
    if (blocks) await using(`built.${file}`, handle => each(blocks.length, async i => {
      const bytes = take(handle, Math.min(BLOCK, size - i * BLOCK) + SEAL, i * (BLOCK + SEAL));
      // The nonce of each block is that of its last write, so an older copy put back in its place does not open.
      parts[i] = new Blob([await unseal(Uint8Array.from(blocks[i].iv), bytes)]);
    }));
    files.push([path, blocks ? new Blob(parts) : null, mode, at, ino]);
  }
  // Only what opened whole stands for the next write.
  kept = ours;
  return files;
}

/** Writes `files` in place of what there is, of which the blocks that are the same stay. */
async function write(files) {
  const stays = new Set(files.filter(([, blob]) => blob).map(([path]) => path)), was = new Map((kept ?? []).filter(one => one.blocks && stays.has(one.path)).map(one => [one.path, one]));
  const taken = new Set([...was.values()].map(one => one.file)), names = new Set([...taken].map(file => `built.${file}`)), now = [];
  const all = files.reduce((sum, [, blob]) => sum + (blob?.size ?? 0), 0), {quota, usage} = await navigator.storage.estimate();
  let here = 0;
  for (const [, file] of await held()) here += (await file.getFile()).size;
  // An empty state is none.
  if (!files.length || quota - usage + here < all + ROOM) return drop();
  // What no file of these goes on from makes room first. But for that, what there is stands until the first block changes.
  if ((await held(names)).length) await drop(names);
  let emptied;
  const empties = () => emptied ??= using('built', handle => handle.truncate(0));
  kept = null;
  for (const [path, blob, mode, at, ino] of files) {
    if (!blob) { now.push({path, mode, at, ino}); continue; }
    const old = was.get(path), blocks = [];
    let file = old?.file ?? 0;
    if (!old) { while (taken.has(file)) file++; taken.add(file); }
    await using(`built.${file}`, async handle => {
      const count = Math.ceil(blob.size / BLOCK);
      await each(count, async i => {
        const bytes = new Uint8Array(await blob.slice(i * BLOCK, (i + 1) * BLOCK).arrayBuffer()), digest = btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))));
        if (old?.blocks[i]?.digest === digest) { blocks[i] = old.blocks[i]; return; }
        const iv = fresh(), sealed = new Uint8Array(await seal(iv, bytes));
        await empties();
        put(handle, sealed, i * (BLOCK + SEAL));
        blocks[i] = {iv: [...iv], digest};
      });
      const size = blob.size + count * SEAL;
      if (handle.getSize() !== size) { await empties(); handle.truncate(size); }
    });
    now.push({path, size: blob.size, mode, at, ino, file, blocks});
  }
  await using('built', async handle => {
    const iv = fresh();
    handle.truncate(0);
    put(handle, new Uint8Array(await new Blob([iv, await seal(iv, encoder.encode(JSON.stringify({by: import.meta.url, files: now})))]).arrayBuffer()), 0);
  });
  kept = now;
}
/** Does `work`; where that fails, what is on the disk goes, as nothing reads it and it takes the room of the person's files. But a file
 *  that the worker of the page before still holds is no damage. */
const whole = work => work.catch(async error => { if (error?.name !== 'NoModificationAllowedError') await drop().catch(() => {}); throw error; });

let last = Promise.resolve();
self.onmessage = ({data}) => {
  last = last.then(() => data.pool ? opened(data) : whole(data.files ? write(data.files) : read())).then(files => self.postMessage({files}), error => self.postMessage({error: `${error?.name}: ${error?.message}`}));
};
