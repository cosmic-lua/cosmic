// Runs a cosmic program built for wasm (`cosmic build --arch wasi-wasm32`)
// in a web worker, or in Node: the calls of WASI preview 1 over files in
// memory and in the browser's private storage, and streams a program opens
// by URL. While the program waits, the worker's thread is free.
//
//   const host = new Host({args: ['name', 'word'], out: (fd, bytes) => ...});
//   await host.mount('/data', await PrivateFiles.open('my-app'));
//   const status = await host.run(await WebAssembly.compileStreaming(fetch('name')));
//
// A program opens `/dev/url/<url>` as a stream: `ws:` and `wss:` are a
// WebSocket, with its subprotocols after a `#`, and `schemes` adds others.

const E = {OK: 0, AGAIN: 6, BADF: 8, CONNREFUSED: 14, CONNRESET: 15, EXIST: 20, INVAL: 28, IO: 29, ISDIR: 31, NOENT: 44,
  NOSPC: 51, NOSYS: 52, NOTDIR: 54, NOTEMPTY: 55, PIPE: 64, SPIPE: 70, XDEV: 75};
const KIND = {device: 2, dir: 3, file: 4, stream: 6};
const POLL_IN = 1, POLL_OUT = 2;
const UNREAD_MOST = 64 << 20, UNSENT_MOST = 1 << 20;
const encoder = new TextEncoder(), decoder = new TextDecoder();

class Exit extends Error {
  constructor(status) { super('exit ' + status); this.status = status; }
}
class Refusal extends Error {
  constructor(errno) { super('errno ' + errno); this.errno = errno; }
}
const refuse = errno => { throw new Refusal(errno); };

/** A stream of bytes between the program and the page. Its handler, `{write(bytes), close(), unsent?()}`, has what the
 *  program writes; whoever feeds it calls `opened`, `push`, `end` and `fail`. */
class Stream {
  constructor(host) { Object.assign(this, {host, kind: 'stream', chunks: [], unread: 0, open: false, ended: false, failed: 0}); }
  opened() { this.open = true; this.host.changed(); }
  push(bytes) {
    if (this.ended || bytes.length === 0) return;
    this.chunks.push(bytes);
    this.unread += bytes.length;
    if (this.unread > UNREAD_MOST) { this.fail('more than 64 MB unread'); this.handler?.close(); }
    this.host.changed();
  }
  end() { this.ended = true; this.host.changed(); }
  fail(message) {
    if (this.ended) return;
    this.failed = this.open ? E.CONNRESET : E.CONNREFUSED;
    this.host.out(2, encoder.encode(`${this.url ?? 'stream'}: ${message}\n`));
    this.end();
  }
  readable() { return this.unread > 0 || this.ended; }
  writable() { return this.ended || (this.open && (this.handler?.unsent?.() ?? 0) < UNSENT_MOST); }
  read(into) {
    if (this.unread === 0) return this.failed ? refuse(this.failed) : this.ended ? 0 : refuse(E.AGAIN);
    let at = 0;
    while (at < into.length && this.chunks.length > 0) {
      const first = this.chunks[0], part = first.subarray(0, into.length - at);
      into.set(part, at);
      at += part.length;
      if (part.length === first.length) this.chunks.shift(); else this.chunks[0] = first.subarray(part.length);
    }
    this.unread -= at;
    return at;
  }
  write(bytes) {
    if (this.ended) refuse(this.failed || E.PIPE);
    if (!this.writable()) refuse(E.AGAIN);
    this.handler.write(bytes);
    return bytes.length;
  }
  close() { this.ended = true; this.chunks = []; this.unread = 0; this.handler?.close(); }
}

function webSocket(url, stream) {
  const mark = url.indexOf('#');
  const socket = new WebSocket(mark < 0 ? url : url.slice(0, mark), mark < 0 ? [] : url.slice(mark + 1).split(','));
  socket.binaryType = 'arraybuffer';
  socket.onopen = () => stream.opened();
  socket.onmessage = ({data}) => stream.push(typeof data === 'string' ? encoder.encode(data) : new Uint8Array(data));
  socket.onclose = ({code, reason, wasClean}) => {
    if (wasClean && stream.open) stream.end(); else stream.fail(`the connection failed (${code}${reason && ': ' + reason})`);
  };
  return {write: bytes => socket.send(bytes), close: () => socket.close(), unsent: () => socket.bufferedAmount};
}

/** The bytes of a file in memory. */
class MemoryBytes {
  constructor(bytes = new Uint8Array()) { this.bytes = bytes; this.size = bytes.length; }
  read(into, at) {
    const part = this.bytes.subarray(at, Math.min(at + into.length, this.size));
    into.set(part);
    return part.length;
  }
  write(from, at) {
    this.room(at + from.length);
    this.bytes.set(from, at);
    this.size = Math.max(this.size, at + from.length);
    return from.length;
  }
  room(size) {
    if (size <= this.bytes.length) return;
    const wider = new Uint8Array(Math.max(size, this.bytes.length * 2, 256));
    wider.set(this.bytes.subarray(0, this.size));
    this.bytes = wider;
  }
  resize(size) {
    this.room(size);
    if (size < this.size) this.bytes.fill(0, size, this.size);
    this.size = size;
  }
  flush() {}
}
const memoryFiles = {create: () => new MemoryBytes(), move() {}, remove() {}, list: () => []};

// A file of the pool: two places for its header, written in turn so that one
// of them is whole at every moment, then its bytes. Where the pool has a key,
// each header and each block of the bytes is sealed: a nonce, what it holds,
// and a tag.
const HEADER = 4096, BYTES = 2 * HEADER, SPARE = 16, BLOCK = 4096, NONCE = 24, TAG = 16, SEAL = NONCE + TAG;
const FOR = {header: 0, block: 1, pool: 2};

function digest(bytes) {
  let sum = 0x811c9dc5;
  for (const byte of bytes) sum = Math.imul(sum ^ byte, 0x01000193) >>> 0;
  return sum;
}

/** XChaCha20-Poly1305 under one key, by an instance of `module` that runs no program (core/wasm/seal.c). */
class Cipher {
  static async open(key, module) {
    if (!(key instanceof Uint8Array) || key.length !== 32) throw new Error('a key is a Uint8Array of 32 bytes');
    if (!(module instanceof WebAssembly.Module)) throw new Error('a key takes `module` too, a compiled cosmic program, for its cipher');
    const cipher = new Cipher(), host = new Host();
    const {exports} = await WebAssembly.instantiate(module, {wasi_snapshot_preview1: host.calls()});
    host.memory = exports.memory;
    Object.assign(cipher, {exports, box: exports.cosmic_wasm_sealed.value});
    cipher.part(0, 32).set(key);
    return cipher;
  }
  /** A part of the box, asked for each time: an instance whose memory grows gives up the old. */
  part(at, length) { return new Uint8Array(this.exports.memory.buffer, this.box + at, length); }
  get nonce() { return this.part(32, NONCE); }
  get bound() { return this.part(56, 25); }
  get data() { return this.part(81, BLOCK + TAG); }
  /** What a seal is bound to, so that no other opens in its place: its use, the file's id and the block's number. */
  bind(use, id, number) {
    const bound = this.bound;
    bound[0] = use;
    bound.set(id, 1);
    new DataView(bound.buffer, bound.byteOffset).setBigUint64(17, BigInt(number), true);
  }
  seal(use, id, number, bytes) {
    this.bind(use, id, number);
    crypto.getRandomValues(this.nonce);
    this.data.set(bytes);
    if (!this.exports.cosmic_wasm_seal(bytes.length)) refuse(E.IO);
    const sealed = new Uint8Array(bytes.length + SEAL);
    sealed.set(this.nonce);
    sealed.set(this.data.subarray(0, bytes.length + TAG), NONCE);
    return sealed;
  }
  /** What `sealed` holds, or null where it was not sealed so. */
  unseal(use, id, number, sealed) {
    if (sealed.length < SEAL) return null;
    this.bind(use, id, number);
    this.nonce.set(sealed.subarray(0, NONCE));
    this.data.set(sealed.subarray(NONCE));
    return this.exports.cosmic_wasm_open(sealed.length - NONCE) ? this.data.slice(0, sealed.length - SEAL) : null;
  }
}
const NO_ID = new Uint8Array(16);

class PooledBytes {
  constructor(handle, cipher) { Object.assign(this, {handle, cipher, turn: 0, size: Math.max(0, handle.getSize() - BYTES)}); }
  header(place) {
    let block = new Uint8Array(HEADER);
    if (this.handle.read(block, {at: place * HEADER}) < HEADER) return null;
    if (this.cipher) block = this.cipher.unseal(FOR.header, NO_ID, place, block);
    if (!block) return null;
    const view = new DataView(block.buffer), length = view.getUint32(4, true);
    if (length === 0 || length > block.length - 8 || digest(block.subarray(4)) !== view.getUint32(0, true)) return null;
    return JSON.parse(decoder.decode(block.subarray(8, 8 + length)));
  }
  /** Names the file, whose name is what the header says; no name is a spare. */
  name(entry, turn) {
    let block = new Uint8Array(HEADER - (this.cipher ? SEAL : 0));
    const text = encoder.encode(JSON.stringify({...entry, turn}));
    if (text.length > block.length - 8) refuse(E.INVAL);
    block.set(text, 8);
    const view = new DataView(block.buffer);
    view.setUint32(4, text.length, true);
    view.setUint32(0, digest(block.subarray(4)), true);
    this.place = 1 - (this.place ?? 1);
    if (this.cipher) block = this.cipher.seal(FOR.header, NO_ID, this.place, block);
    this.put(block, this.place * HEADER);
    this.handle.flush();
    this.turn = turn;
  }
  put(bytes, at) {
    let wrote = 0;
    try { wrote = this.handle.write(bytes, {at}); } catch { /* as one that wrote nothing */ }
    if (wrote !== bytes.length) refuse(E.NOSPC);
  }
  cut(size) { try { this.handle.truncate(size); } catch { refuse(E.NOSPC); } }
  /** What the header holds of the bytes. */
  about() { return {}; }
  begin() {}
  read(into, at) { return at >= this.size ? 0 : this.handle.read(into, {at: at + BYTES}); }
  write(from, at) {
    this.put(from, at + BYTES);
    this.size = Math.max(this.size, at + from.length);
    return from.length;
  }
  resize(size) {
    this.cut(size + BYTES);
    this.size = size;
  }
  flush() { this.handle.flush(); }
}

/** The same, each block of its bytes sealed. The last block is as long as what it holds. */
class SealedBytes extends PooledBytes {
  constructor(handle, cipher) {
    super(handle, cipher);
    const whole = Math.floor(this.size / (BLOCK + SEAL)), rest = this.size % (BLOCK + SEAL);
    this.size = whole * BLOCK + Math.max(0, rest - SEAL);
  }
  about() { return {id: Array.from(this.id)}; }
  begin(entry) {
    this.id = Uint8Array.from(entry?.id ?? crypto.getRandomValues(new Uint8Array(16)));
    this.last = null;
  }
  place_of(number) { return BYTES + number * (BLOCK + SEAL); }
  load(number) {
    if (this.last?.number === number) return this.last.bytes;
    const length = Math.min(BLOCK, this.size - number * BLOCK);
    if (length <= 0) return new Uint8Array();
    const sealed = new Uint8Array(length + SEAL);
    const got = this.handle.read(sealed, {at: this.place_of(number)});
    const bytes = got === sealed.length ? this.cipher.unseal(FOR.block, this.id, number, sealed) : null;
    if (!bytes) refuse(E.IO);
    this.last = {number, bytes};
    return bytes;
  }
  store(number, bytes) {
    this.last = null;
    this.put(this.cipher.seal(FOR.block, this.id, number, bytes), this.place_of(number));
    this.last = {number, bytes};
    this.size = Math.max(this.size, number * BLOCK + bytes.length);
  }
  read(into, at) {
    let done = 0;
    while (done < into.length && at + done < this.size) {
      const number = Math.floor((at + done) / BLOCK), from = (at + done) % BLOCK;
      const part = this.load(number).subarray(from, from + into.length - done);
      into.set(part, done);
      done += part.length;
    }
    return done;
  }
  write(from, at) {
    if (at > this.size) this.resize(at);
    let done = 0;
    while (done < from.length) {
      const number = Math.floor((at + done) / BLOCK), to = (at + done) % BLOCK;
      const part = from.subarray(done, done + BLOCK - to), held = Math.min(BLOCK, this.size - number * BLOCK);
      const bytes = new Uint8Array(Math.max(held, to + part.length));
      // A block written whole is not read: one that a loss of power cut short is so made good.
      if (to > 0 || part.length < held) bytes.set(this.load(number));
      bytes.set(part, to);
      this.store(number, bytes);
      done += part.length;
    }
    return done;
  }
  resize(size) {
    const number = Math.floor(size / BLOCK), rest = size % BLOCK;
    if (size < this.size) {
      const kept = rest > 0 ? this.load(number).slice(0, rest) : null;
      this.last = null;
      this.cut(this.place_of(number));
      this.size = number * BLOCK;
      if (kept) this.store(number, kept);
    }
    // A hole is written as zeros, sealed: one left would open as no block does.
    while (this.size < size) {
      const last = Math.floor(this.size / BLOCK), bytes = new Uint8Array(Math.min(BLOCK, size - last * BLOCK));
      if (this.size % BLOCK > 0) bytes.set(this.load(last));
      this.store(last, bytes);
    }
  }
}

/** Files that outlive the page, in the browser's private storage of its origin. The browser opens a file there only
 *  while the thread is free, and a program opens one at any time, so this keeps a pool of open files and names them in
 *  their first bytes. One worker at a time has a pool: a second is refused. */
export class PrivateFiles {
  /** Opens the pool `name`, or makes it. One made with `key`, 32 bytes, is sealed: names and bytes are read and changed
   *  with that key alone, and a changed byte is an I/O error. That hides neither how many files there are nor how long
   *  each is, and an older copy of a file or a block, put back in its own place, is not told from the new. `module` is
   *  a compiled cosmic program, whose cipher a pool with a key uses. */
  static async open(name, {key, module} = {}) {
    const files = new PrivateFiles();
    Object.assign(files, {spare: [], named: new Map(), turn: 0, cipher: key === undefined ? null : await Cipher.open(key, module)});
    const root = await navigator.storage.getDirectory();
    files.directory = await root.getDirectoryHandle(name, {create: true});
    const found = [];
    for await (const [at, handle] of files.directory.entries()) if (/^\d+$/.test(at)) found.push([Number(at), handle]);
    files.count = Math.max(0, ...found.map(([at]) => at + 1));
    try {
      files.about = await (await files.directory.getFileHandle('pool', {create: true})).createSyncAccessHandle();
      files.check(name, found.length > 0);
      for (const [, handle] of found) files.take(files.pooled(await handle.createSyncAccessHandle()));
      await files.refill();
    } catch (error) {
      files.close();
      if (error.name !== 'NoModificationAllowedError') throw error;
      throw new Error(`the files "${name}" are open in another tab or worker: close it, then load this page again`);
    }
    return files;
  }
  /** Holds the pool to the key it was made with, or to none: its file `pool` is one sealed word, or empty. */
  check(name, used) {
    const sealed = new Uint8Array(this.about.getSize());
    this.about.read(sealed, {at: 0});
    if (sealed.length === 0 && !used && this.cipher) {
      this.about.write(this.cipher.seal(FOR.pool, NO_ID, 0, encoder.encode('cosmic')), {at: 0});
      this.about.flush();
      return;
    }
    if (sealed.length > 0 && !this.cipher) throw new Error(`the files "${name}" are sealed: open them with their key`);
    if (sealed.length === 0 && this.cipher) throw new Error(`the files "${name}" were made with no key: open them with none`);
    if (this.cipher && !this.cipher.unseal(FOR.pool, NO_ID, 0, sealed)) throw new Error(`the files "${name}" were sealed with another key`);
  }
  pooled(handle) { return this.cipher ? new SealedBytes(handle, this.cipher) : new PooledBytes(handle, null); }
  take(bytes) {
    const headers = [bytes.header(0), bytes.header(1)];
    bytes.place = (headers[1]?.turn ?? -1) > (headers[0]?.turn ?? -1) ? 1 : 0;
    const entry = headers[bytes.place];
    if (entry) {
      bytes.turn = entry.turn;
      this.turn = Math.max(this.turn, entry.turn);
    }
    if (!entry?.path) {
      if (bytes.size > 0) bytes.resize(0);
      return this.spare.push(bytes);
    }
    bytes.kind = entry.kind;
    bytes.begin(entry);
    // A rename onto a file ends with two of the name when it is cut off: the later one holds.
    const other = this.named.get(entry.path);
    if (other && other.turn > bytes.turn) return this.release(bytes);
    if (other) this.release(other);
    this.named.set(entry.path, bytes);
  }
  release(bytes) {
    bytes.name({}, ++this.turn);
    bytes.resize(0);
    this.spare.push(bytes);
  }
  async refill() {
    while (this.spare.length < SPARE) {
      const handle = await this.directory.getFileHandle(String(this.count++), {create: true});
      this.spare.push(this.pooled(await handle.createSyncAccessHandle()));
    }
  }
  get low() { return this.spare.length < SPARE / 2; }
  create(path, kind) {
    const bytes = this.spare.pop() ?? refuse(E.NOSPC);
    bytes.kind = kind;
    bytes.begin();
    bytes.name({path, kind, ...bytes.about()}, ++this.turn);
    this.named.set(path, bytes);
    return bytes;
  }
  move(bytes, from, to) {
    bytes.name({path: to, kind: bytes.kind, ...bytes.about()}, ++this.turn);
    this.named.delete(from);
    this.named.set(to, bytes);
  }
  /** Takes the name off now; the bytes stay until `release`, for a program that has the file open. */
  remove(bytes, path) {
    if (this.named.get(path) === bytes) this.named.delete(path);
    bytes.name({}, ++this.turn);
  }
  list() { return [...this.named].map(([path, bytes]) => ({path, kind: bytes.kind, bytes})); }
  close() {
    this.about?.close();
    for (const bytes of [...this.spare, ...this.named.values()]) bytes.handle.close();
  }
}

export class Host {
  /** `args` with the program's name first, `env`, `files` (path to Uint8Array) in memory, `out(fd, bytes)` for what the
   *  program prints, and `schemes` (name to `(url, stream) => handler`). */
  constructor({args = ['cosmic'], env = {}, files = {}, out = () => {}, schemes = {}} = {}) {
    Object.assign(this, {args, env, out, schemes: {ws: webSocket, wss: webSocket, ...schemes}, inodes: 1, mounts: []});
    this.nodes = new Map();
    for (const path of ['/', '/tmp']) this.nodes.set(path, this.node('dir', null, memoryFiles));
    for (const [path, bytes] of Object.entries(files)) {
      this.parents(path);
      this.nodes.set(path, this.node('file', new MemoryBytes(bytes), memoryFiles));
    }
    /** What the program reads as its input: `stdin.push(bytes)`, then `stdin.end()`. */
    this.stdin = new Stream(this);
    this.descriptors = new Map([[0, this.stdin], [1, {kind: 'device'}], [2, {kind: 'device'}], [3, {kind: 'dir', path: '/'}]]);
  }

  node(kind, bytes, store) { return {kind, bytes, store, inode: this.inodes++, time: Date.now(), users: 0}; }
  parents(path) {
    for (let at = path.indexOf('/', 1); at > 0; at = path.indexOf('/', at + 1)) {
      const parent = path.slice(0, at);
      if (!this.nodes.has(parent)) this.nodes.set(parent, this.node('dir', null, memoryFiles));
    }
  }
  /** Puts the files of `store` ([`PrivateFiles`]) under the directory `path`. */
  mount(path, store) {
    this.parents(path + '/');
    this.mounts.push({path, store});
    for (const {path: within, kind, bytes} of store.list()) this.nodes.set(path + within, this.node(kind, bytes, store));
  }
  /** The store of the files under `path`, and their path in it. */
  store(path) {
    const mount = this.mounts.find(one => path.startsWith(one.path + '/'));
    return mount ? {store: mount.store, within: path.slice(mount.path.length)} : {store: memoryFiles, within: path};
  }

  /** Runs `module` until it ends, and resolves to its exit status. */
  async run(module) {
    const imports = {wasi_snapshot_preview1: this.calls()};
    const {exports} = await WebAssembly.instantiate(module, imports);
    this.memory = exports.memory;
    try {
      let status = exports.cosmic_wasm_start();
      while (status === -1) {
        await this.wait(exports.cosmic_wasm_waiting.value);
        status = exports.cosmic_wasm_resume();
      }
      return status;
    } catch (error) {
      if (error instanceof Exit) return error.status;
      throw error;
    }
  }

  get view() { return new DataView(this.memory.buffer); }
  bytes(at, length) { return new Uint8Array(this.memory.buffer, at, length); }

  /** Whether what the program waits for has come. */
  ready(list) {
    return list.some(([fd, events]) => {
      const open = this.descriptors.get(fd);
      return open?.kind !== 'stream' || ((events & POLL_IN) && open.readable()) || ((events & POLL_OUT) && open.writable()) || open.failed;
    });
  }
  async wait(record) {
    const view = this.view, fds = view.getUint32(record, true), count = view.getUint32(record + 4, true);
    const timeout = view.getBigInt64(record + 8, true), list = [];
    for (let i = 0; i < count; i++) list.push([view.getInt32(fds + 8 * i, true), view.getInt16(fds + 8 * i + 4, true)]);
    const until = timeout < 0n ? Infinity : performance.now() + Number(timeout) / 1e6;
    for (const {store} of this.mounts) if (store.low) await store.refill();
    await turn();
    for (;;) {
      if (this.ready(list)) return;
      let left = Math.min(until - performance.now(), 0x7fffffff);
      if (left <= 0) return;
      // Nothing tells of a socket that has sent its bytes, so that is asked for.
      if (list.some(([fd, events]) => (events & POLL_OUT) && this.descriptors.get(fd)?.open)) left = Math.min(left, 10);
      await new Promise(resolve => {
        const timer = setTimeout(resolve, left);
        this.wake = () => { clearTimeout(timer); resolve(); };
      });
      this.wake = null;
    }
  }
  changed() { this.wake?.(); }

  text(at, length) { return decoder.decode(this.bytes(at, length).slice()); }
  path(fd, at, length) {
    const from = this.descriptors.get(fd) ?? refuse(E.BADF);
    if (from.kind !== 'dir') refuse(E.NOTDIR);
    const parts = [];
    for (const part of (from.path + '/' + this.text(at, length)).split('/')) {
      if (part === '..') parts.pop(); else if (part !== '' && part !== '.') parts.push(part);
    }
    return '/' + parts.join('/');
  }
  found(path) { return this.nodes.get(path) ?? refuse(E.NOENT); }
  /** Refuses a path whose directory is not there. */
  place(path) {
    const parent = this.nodes.get(path.slice(0, path.lastIndexOf('/')) || '/') ?? refuse(E.NOENT);
    if (parent.kind !== 'dir') refuse(E.NOTDIR);
  }
  children(path) {
    const under = path === '/' ? '/' : path + '/';
    return [...this.nodes].filter(([at]) => at !== '/' && at.startsWith(under) && !at.includes('/', under.length))
      .map(([at, node]) => [at.slice(under.length), node]);
  }
  make(path, kind) {
    this.place(path);
    const {store, within} = this.store(path);
    const node = this.node(kind, store.create(within, kind), store);
    this.nodes.set(path, node);
    return node;
  }
  drop(path, node) {
    this.nodes.delete(path);
    node.store.remove(node.bytes, this.store(path).within);
    node.dropped = true;
    this.unused(node);
  }
  unused(node) { if (node.dropped && node.users === 0 && node.bytes) node.store.release?.(node.bytes); }

  openUrl(url) {
    const stream = new Stream(this), scheme = url.slice(0, url.indexOf(':'));
    const handler = Object.hasOwn(this.schemes, scheme) ? this.schemes[scheme] : refuse(E.NOENT);
    stream.url = url;
    try { stream.handler = handler(url, stream); } catch (error) { stream.fail(error.message); }
    return stream;
  }
  descriptor(open) {
    let fd = 0;
    while (this.descriptors.has(fd)) fd++;
    this.descriptors.set(fd, open);
    return fd;
  }
  file(fd) {
    const open = this.descriptors.get(fd) ?? refuse(E.BADF);
    return open.kind === 'file' ? open : refuse(open.kind === 'dir' ? E.ISDIR : E.SPIPE);
  }
  /** Calls `each` with the parts of an iovec list until one is not filled whole, and gives the total. */
  parts(list, count, each) {
    let total = 0;
    for (let i = 0; i < count; i++) {
      const view = this.view, part = this.bytes(view.getUint32(list + 8 * i, true), view.getUint32(list + 8 * i + 4, true));
      if (part.length === 0) continue;
      let done;
      try { done = each(part, total); } catch (error) { if (total > 0 && error.errno === E.AGAIN) break; throw error; }
      total += done;
      if (done < part.length) break;
    }
    return total;
  }
  stat(at, kind, node) {
    this.bytes(at, 64).fill(0);
    const view = this.view, time = BigInt(Math.round(node?.time ?? 0)) * 1000000n;
    view.setBigUint64(at, 1n, true);
    view.setBigUint64(at + 8, BigInt(node?.inode ?? 0), true);
    view.setUint8(at + 16, KIND[kind]);
    view.setBigUint64(at + 24, 1n, true);
    view.setBigUint64(at + 32, BigInt(kind === 'file' ? node.bytes.size : 0), true);
    for (const place of [40, 48, 56]) view.setBigUint64(at + place, time, true);
  }

  calls() {
    const u32 = (at, value) => this.view.setUint32(at, value, true), u64 = (at, value) => this.view.setBigUint64(at, BigInt(value), true);
    const words = list => list.map(word => encoder.encode(word + '\0'));
    const args = words(this.args), env = words(Object.entries(this.env).map(([name, value]) => `${name}=${value}`));
    const sizes = list => (count, size) => { u32(count, list.length); u32(size, list.reduce((sum, one) => sum + one.length, 0)); };
    const copy = list => (at, to) => { for (const one of list) { u32(at, to); this.bytes(to, one.length).set(one); at += 4; to += one.length; } };
    const now = clock => BigInt(Math.round((clock === 0 ? performance.timeOrigin + performance.now() : performance.now()) * 1e6));
    const time = (node, at, flags) => { if (flags & 2) node.time = Date.now(); else if (flags & 1) node.time = Number(at / 1000000n); };
    const table = {
      args_sizes_get: sizes(args), args_get: copy(args), environ_sizes_get: sizes(env), environ_get: copy(env),
      clock_res_get: (clock, at) => u64(at, 1000), clock_time_get: (clock, precision, at) => u64(at, now(clock)),
      random_get: (at, length) => { for (let i = 0; i < length; i += 65536) crypto.getRandomValues(this.bytes(at + i, Math.min(65536, length - i))); },
      proc_exit: status => { throw new Exit(status); }, sched_yield: () => {},
      fd_close: fd => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        this.descriptors.delete(fd);
        if (open.kind === 'stream') open.close();
        if (open.node) { open.node.users--; this.unused(open.node); }
      },
      fd_renumber: (from, to) => {
        const open = this.descriptors.get(from) ?? refuse(E.BADF);
        if (from === to) return;
        if (this.descriptors.has(to)) table.fd_close(to);
        this.descriptors.delete(from);
        this.descriptors.set(to, open);
      },
      fd_fdstat_get: (fd, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        this.bytes(at, 24).fill(0);
        this.view.setUint8(at, KIND[open.kind]);
        this.view.setUint16(at + 2, open.kind === 'stream' ? 4 : open.flags ?? 0, true);
        // No seek or tell of a device, which is how wasi-libc knows a terminal.
        u64(at + 8, open.kind === 'device' ? 0x1fffffdb : 0x1fffffff);
        u64(at + 16, 0x1fffffff);
      },
      fd_fdstat_set_flags: (fd, flags) => { (this.descriptors.get(fd) ?? refuse(E.BADF)).flags = flags; },
      fd_sync: fd => { this.descriptors.get(fd)?.node?.bytes?.flush(); }, fd_datasync: fd => table.fd_sync(fd),
      fd_advise: () => {}, fd_allocate: (fd, at, length) => {
        const {node} = this.file(fd), size = Number(at + length);
        if (size > node.bytes.size) node.bytes.resize(size);
      },
      fd_filestat_get: (fd, at) => { const open = this.descriptors.get(fd) ?? refuse(E.BADF); this.stat(at, open.kind, open.node ?? this.nodes.get(open.path)); },
      fd_filestat_set_size: (fd, size) => { this.file(fd).node.bytes.resize(Number(size)); },
      fd_filestat_set_times: (fd, access, modified, flags) => time(this.file(fd).node, modified, flags >> 2),
      path_filestat_set_times: (fd, follow, at, length, access, modified, flags) => time(this.found(this.path(fd, at, length)), modified, flags >> 2),
      fd_prestat_get: (fd, at) => { if (fd !== 3) refuse(E.BADF); u32(at, 0); u32(at + 4, 1); },
      fd_prestat_dir_name: (fd, at) => { this.bytes(at, 1)[0] = 47; },
      fd_seek: (fd, by, from, at) => {
        const open = this.file(fd), to = Number(by) + (from === 0 ? 0 : from === 1 ? open.at : open.node.bytes.size);
        if (to < 0) refuse(E.INVAL);
        open.at = to;
        u64(at, to);
      },
      fd_tell: (fd, at) => u64(at, this.file(fd).at),
      fd_read: (fd, list, count, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        if (open.kind === 'device') return u32(at, 0);
        if (open.kind === 'stream') return u32(at, this.parts(list, count, part => open.read(part)));
        const {node} = this.file(fd), total = this.parts(list, count, (part, done) => node.bytes.read(part, open.at + done));
        open.at += total;
        u32(at, total);
      },
      fd_pread: (fd, list, count, from, at) => {
        const {node} = this.file(fd);
        u32(at, this.parts(list, count, (part, done) => node.bytes.read(part, Number(from) + done)));
      },
      fd_write: (fd, list, count, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        if (open.kind === 'device') return u32(at, this.parts(list, count, part => { this.out(fd, part.slice()); return part.length; }));
        if (open.kind === 'stream') return u32(at, this.parts(list, count, part => open.write(part.slice()))); // a copy, which a handler may keep
        const {node} = this.file(fd);
        if (open.flags & 1) open.at = node.bytes.size;
        const total = this.parts(list, count, (part, done) => node.bytes.write(part, open.at + done));
        open.at += total;
        node.time = Date.now();
        u32(at, total);
      },
      fd_pwrite: (fd, list, count, to, at) => {
        const {node} = this.file(fd);
        node.time = Date.now();
        u32(at, this.parts(list, count, (part, done) => node.bytes.write(part, Number(to) + done)));
      },
      fd_readdir: (fd, to, length, cookie, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        if (open.kind !== 'dir') refuse(E.NOTDIR);
        // One list for one reading: a program may remove what it is told of.
        if (cookie === 0n || !open.list) open.list = this.children(open.path);
        let used = 0;
        for (let i = Number(cookie); i < open.list.length && used < length; i++) {
          const [name, node] = open.list[i], text = encoder.encode(name), entry = new Uint8Array(24 + text.length), view = new DataView(entry.buffer);
          view.setBigUint64(0, BigInt(i + 1), true);
          view.setBigUint64(8, BigInt(node.inode), true);
          view.setUint32(16, text.length, true);
          view.setUint8(20, KIND[node.kind]);
          entry.set(text, 24);
          const part = entry.subarray(0, length - used);
          this.bytes(to + used, part.length).set(part);
          used += part.length;
        }
        u32(at, used);
      },
      path_open: (fd, follow, name, length, how, rights, inherited, flags, at) => {
        const given = this.text(name, length), url = given.match(/^\/?dev\/url\/(.*)$/s);
        if (url && this.descriptors.get(fd)?.path === '/') return u32(at, this.descriptor(this.openUrl(url[1])));
        const path = this.path(fd, name, length);
        let node = this.nodes.get(path);
        if (node && (how & 5) === 5) refuse(E.EXIST);
        if (!node && !(how & 1)) refuse(E.NOENT);
        if ((how & 2) && node && node.kind !== 'dir') refuse(E.NOTDIR);
        node ??= this.make(path, 'file');
        if (node.kind === 'dir') return u32(at, this.descriptor({kind: 'dir', path, flags}));
        if (how & 8) node.bytes.resize(0);
        node.users++;
        u32(at, this.descriptor({kind: 'file', node, at: 0, flags}));
      },
      path_filestat_get: (fd, follow, name, length, at) => { const node = this.found(this.path(fd, name, length)); this.stat(at, node.kind, node); },
      path_create_directory: (fd, name, length) => {
        const path = this.path(fd, name, length);
        if (this.nodes.has(path)) refuse(E.EXIST);
        this.make(path, 'dir');
      },
      path_remove_directory: (fd, name, length) => {
        const path = this.path(fd, name, length), node = this.found(path);
        if (node.kind !== 'dir') refuse(E.NOTDIR);
        if (path === '/' || this.mounts.some(mount => mount.path === path)) refuse(E.INVAL);
        if (this.children(path).length > 0) refuse(E.NOTEMPTY);
        this.drop(path, node);
      },
      path_unlink_file: (fd, name, length) => {
        const path = this.path(fd, name, length), node = this.found(path);
        if (node.kind === 'dir') refuse(E.ISDIR);
        this.drop(path, node);
      },
      path_rename: (fd, name, length, other, to, size) => {
        const from = this.path(fd, name, length), into = this.path(other, to, size), node = this.found(from), old = this.nodes.get(into);
        if (from === into) return;
        this.place(into);
        if (into.startsWith(from + '/') || this.mounts.some(mount => mount.path === from || mount.path === into)) refuse(E.INVAL);
        if (this.store(into).store !== this.store(from).store) refuse(E.XDEV);
        if (old && (old.kind === 'dir') !== (node.kind === 'dir')) refuse(old.kind === 'dir' ? E.ISDIR : E.NOTDIR);
        if (old?.kind === 'dir' && this.children(into).length > 0) refuse(E.NOTEMPTY);
        for (const [path, one] of [...this.nodes].filter(([path]) => path === from || path.startsWith(from + '/'))) {
          const moved = into + path.slice(from.length);
          one.store.move(one.bytes, this.store(path).within, this.store(moved).within);
          this.nodes.delete(path);
          this.nodes.set(moved, one);
        }
        if (old) {
          old.store.remove(old.bytes, null);
          old.dropped = true;
          this.unused(old);
        }
      },
      path_readlink: () => refuse(E.INVAL),
      // Asked by poll(2) of what is ready now, and by a sleep that cannot give the thread back, which holds it here.
      poll_oneoff: (list, to, count, at) => {
        const view = this.view, events = [];
        let first = null;
        for (let i = 0; i < count; i++) {
          const one = list + 48 * i, tag = view.getUint8(one + 8), said = view.getBigUint64(one, true);
          if (tag === 0) {
            const clock = view.getUint32(one + 16, true), given = view.getBigUint64(one + 24, true);
            const until = view.getUint16(one + 40, true) & 1 ? given : now(clock) + given;
            if (!first || until < first.until) first = {clock, until, said};
            continue;
          }
          const open = this.descriptors.get(view.getUint32(one + 16, true));
          const ready = !open || open.kind !== 'stream' || (tag === 1 ? open.readable() : open.writable());
          if (ready) events.push({said, tag, errno: !open ? E.BADF : open.failed || 0, bytes: open?.unread ?? 1, closed: open?.ended && !open.unread});
        }
        if (events.length === 0 && first) {
          while (now(first.clock) < first.until);
          events.push({said: first.said, tag: 0, errno: 0, bytes: 0, closed: false});
        }
        events.forEach(({said, tag, errno, bytes, closed}, i) => {
          const event = to + 32 * i;
          this.bytes(event, 32).fill(0);
          view.setBigUint64(event, said, true);
          view.setUint16(event + 8, errno, true);
          view.setUint8(event + 10, tag);
          view.setBigUint64(event + 16, BigInt(bytes), true);
          view.setUint16(event + 24, closed ? 1 : 0, true);
        });
        u32(at, events.length);
      },
    };
    const guarded = call => (...words) => {
      try { call(...words); return E.OK; } catch (error) { if (error instanceof Refusal) return error.errno; throw error; }
    };
    return new Proxy({}, {get: (_, name) => guarded(table[name] ?? (() => refuse(E.NOSYS)))});
  }
}

// One turn of the event loop, sooner than a timer gives one.
const turns = [];
let channel;
function turn() {
  if (globalThis.setImmediate) return new Promise(resolve => setImmediate(resolve));
  if (!channel) {
    channel = new MessageChannel();
    channel.port1.onmessage = () => turns.shift()();
  }
  return new Promise(resolve => { turns.push(resolve); channel.port2.postMessage(0); });
}
