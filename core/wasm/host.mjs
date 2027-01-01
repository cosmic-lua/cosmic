// Runs a cosmic program built for wasm (`cosmic build --arch wasi-wasm32`)
// in a web worker, or in Node: the calls of WASI preview 1 over files in
// memory and in the browser's private storage, and streams a program opens
// by URL. While the program waits, the worker's thread is free.
//
//   const host = new Host({args: ['name', 'word'], out: (fd, bytes) => ...});
//   await host.mount('/data', await PrivateFiles.open('my-app', {key, module}));
//   const status = await host.run(await WebAssembly.compileStreaming(fetch('name')));
//
// A program opens `/dev/url/<url>` as a stream: `ws:` and `wss:` are a
// WebSocket, with its subprotocols after a `#`, and `schemes` adds others.
// Programs listen at ports of the host's own loopback, which `connect` reaches too.
//
// A program is held to a policy where its parent, or the page by `policies`, gives
// one ([`Policy`]): it is refused what no grant of it gives.

/** How long a program that the page runs elsewhere may go on once nobody reads what it prints. */
const UNREAD_MS = 1000;
const E = {OK: 0, ADDRINUSE: 3, ADDRNOTAVAIL: 4, AGAIN: 6, BADF: 8, BUSY: 10, CANCELED: 11, CHILD: 12, CONNREFUSED: 14, CONNRESET: 15, DEADLK: 16, EXIST: 20, INTR: 27, INVAL: 28, IO: 29, ISDIR: 31, LOOP: 32, NOENT: 44,
  NOSPC: 51, NAMETOOLONG: 37, ILSEQ: 25, NOEXEC: 45, ACCES: 2, NOSYS: 52, NOTDIR: 54, NOTEMPTY: 55, PERM: 63, PIPE: 64, ROFS: 69, SPIPE: 70, SRCH: 71, XDEV: 75};
/** WASI's rights to a file, the most bytes a name may have, and the highest descriptor. */
const READS = 2n, WRITES = 64n, ALLOCATES = 256n, SIZES = 1n << 22n, NAME_MOST = 255, DESCRIPTOR_MOST = 65535;
const KIND = {device: 2, dir: 3, file: 4, stream: 6, link: 7};
const LINKS_MOST = 40;
/** SIGNAL_STAMP_UNIT of core/process.h. */
const STAMP_UNIT = 64;
const LOOPBACK = /^(localhost|127(\.\d+){3}|\[::1\])$/i;
const POLL_IN = 1, POLL_OUT = 2;
// What WASI calls O_NONBLOCK; and the bit of a mode that says a named pipe (core/wasm/compat.h).
const NONBLOCK = 4, PIPE = 0o10000;
const UNREAD_MOST = 64 << 20, UNSENT_MOST = 1 << 20, PIPE_MOST = 1 << 16;
const encoder = new TextEncoder(), decoder = new TextDecoder(), strict = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true});

class Exit extends Error {
  constructor(status) { super('exit ' + status); this.status = status; }
}
/** Why a call is refused. It is no Error, which would take the time to note its stack: a build looks for thousands of files that
 *  are not there. */
class Refusal {
  constructor(errno) { this.errno = errno; this.message = 'errno ' + errno; }
  toString() { return this.message; }
}
/** Ends an instance whose process goes on in the program `request` names. */
class Become extends Error {
  constructor(request) { super('exec'); this.request = request; }
}
export const refuse = errno => { throw new Refusal(errno); };
/** Notes that what `node` holds changed now. */
const touched = node => { node.time = node.changed = Date.now(); node.names?.tell(node); recall(node); };
/** The lock of a database that a program in a worker keeps between two reads (core/wasm/leases.c): what `fd_advise` is given to ask for a lease or
 *  give it back, and to take the lock again, and the answer that grants it. A lease is a word of memory that the program shares with its host, so
 *  that neither has to ask the other: nobody reads by it, somebody does, or somebody does and is to give the lock up afterwards. */
const LEASE = {give: 64, take: 65, granted: 100, most: 16, free: 0, idle: 1, taken: 2, wanted: 3};
/** Takes back the locks of `node` that are only kept, and has a program that reads by one give it up after that. `leases` has the words
 *  and the place of each program's. */
function recall(node) {
  for (const [pid, [words, i]] of node.leases ?? []) {
    // The program may begin or end a read between the two.
    for (;;) {
      if (Atomics.compareExchange(words, i, LEASE.idle, LEASE.free) === LEASE.idle) {
        node.leases.delete(pid);
        node.locks = node.locks.filter(lock => lock.owner !== pid);
        break;
      }
      if (Atomics.compareExchange(words, i, LEASE.taken, LEASE.wanted) !== LEASE.idle) break;
    }
  }
}
/** A place in a file or a size, which a call gives as 64 bits: before a file's start there may be what a store keeps of it. */
const place = given => given >= 0n && given <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(given) : refuse(E.INVAL);

/** The files by their paths, and what each directory holds by name, so that to list one does not go through all the files. It has each
 *  [`Watcher`] told of what changes: `watched` counts what they watch. */
class Nodes extends Map {
  held = new Map();
  watched = 0;
  /** Tells who watches `node`, or the directory that it is in, that it changed; that it `moved` where it went from its name. */
  tell(node, moved = false) {
    if (this.watched === 0) return;
    for (const [watcher, {id, whole}] of node.watchers ?? []) if (moved || whole) watcher.add(moved ? -id : id);
    const above = node.at === '/' ? null : this.get(node.at.slice(0, node.at.lastIndexOf('/')) || '/');
    for (const [watcher, {id, whole}] of above?.watchers ?? []) if (whole) watcher.add(id);
  }
  within(path) { return this.held.get(path === '/' ? '' : path) ?? []; }
  set(path, node) {
    const at = path.lastIndexOf('/'), above = path.slice(0, at);
    if (path !== '/') { if (!this.held.has(above)) this.held.set(above, new Map()); this.held.get(above).set(path.slice(at + 1), node); }
    const before = this.get(path);
    if (before && before !== node) this.tell(before, true);
    Object.assign(node, {at: path, names: this});
    super.set(path, node);
    this.tell(node);
    return this;
  }
  delete(path) {
    const at = path.lastIndexOf('/'), beside = this.held.get(path.slice(0, at));
    if (beside?.delete(path.slice(at + 1)) && beside.size === 0) this.held.delete(path.slice(0, at));
    const node = this.get(path);
    if (node) this.tell(node, true);
    return super.delete(path);
  }
}

/** A stream of bytes between the program and the page. Its handler, `{write(bytes), close(), unsent?()}`, has what the
 *  program writes; whoever feeds it calls `opened`, `push`, `end` and `fail`. */
class Stream {
  constructor(host) { Object.assign(this, {host, kind: 'stream', chunks: [], unread: 0, marks: 0, open: false, ended: false, failed: 0}); }
  opened() { this.open = true; this.begins(); this.host.shared.changed(); }
  /** Writes `first`, which goes before all that the program writes, once there is a handler to take it. */
  begins() { if (!this.open || !this.first || !this.handler) return; this.handler.write(this.first); this.first = null; }
  push(bytes) {
    if (this.ended || bytes.length === 0) return;
    this.chunks.push(bytes);
    this.unread += bytes.length;
    if (this.unread > UNREAD_MOST) { this.fail('more than 64 MB unread'); this.handler?.close(); }
    this.host.shared.changed();
  }
  end() { this.ended = true; this.host.shared.changed(); }
  /** Ends what is read once, as Ctrl-D does at a terminal; what comes after it is there to read. */
  mark() { this.chunks.push(new Uint8Array()); this.marks++; this.host.shared.changed(); }
  fail(message) {
    if (this.ended) return;
    this.failed = this.open ? E.CONNRESET : E.CONNREFUSED;
    this.host.out(2, encoder.encode(`${this.url ?? 'stream'}: ${message}\n`));
    this.end();
  }
  readable() { return this.unread > 0 || this.marks > 0 || this.ended; }
  writable() { return this.ended || (this.open && (this.handler?.unsent?.() ?? 0) < UNSENT_MOST); }
  /** Reads into `into`, `done` bytes after what the same call has read: an end is told to the call that finds it first. */
  read(into, done = 0) {
    if (this.chunks[0]?.length === 0) {
      if (done === 0) { this.chunks.shift(); this.marks--; }
      return 0;
    }
    if (this.unread === 0) return this.failed ? refuse(this.failed) : this.ended ? 0 : refuse(E.AGAIN);
    let at = 0;
    while (at < into.length && this.chunks[0]?.length > 0) {
      const first = this.chunks[0], part = first.subarray(0, into.length - at);
      into.set(part, at);
      at += part.length;
      if (part.length === first.length) this.chunks.shift(); else this.chunks[0] = first.subarray(part.length);
    }
    this.unread -= at;
    this.handler?.taken?.();
    return at;
  }
  write(bytes) {
    if (this.ended) refuse(this.failed || E.PIPE);
    if (!this.writable()) refuse(E.AGAIN);
    this.handler.write(bytes);
    return bytes.length;
  }
  /** Takes `bytes` back, which were read of it and not used. */
  back(bytes) { this.chunks.unshift(bytes); this.unread += bytes.length; this.host.shared.changed(); }
  close() { this.ended = true; this.chunks = []; this.unread = 0; this.handler?.close(); }
}

/** What a program watches ([`cosmic.watch`]): a stream of the numbers of the files that changed since it was read, each once and below 0
 *  where the file went from its name. */
class Watcher {
  constructor(shared) { Object.assign(this, {shared, kind: 'stream', nodes: new Map(), came: new Set(), last: 0}); }
  add(id) { if (this.came.has(id)) return; this.came.add(id); this.shared.changed(); }
  watch(node, whole) {
    node.watchers ??= new Map();
    let one = node.watchers.get(this);
    if (!one) {
      // Without it nobody would tell of what another worker writes.
      if (node.bytes instanceof SharedBytes && !Atomics.waitAsync) refuse(E.NOSYS);
      node.watchers.set(this, one = {id: ++this.last, whole});
      this.nodes.set(one.id, node);
      this.shared.nodes.watched++;
      if (node.bytes instanceof SharedBytes) heed(node);
    }
    one.whole ||= whole;
    return one.id;
  }
  unwatch(id) {
    const node = this.nodes.get(id) ?? refuse(E.INVAL);
    node.watchers.delete(this);
    this.nodes.delete(id);
    this.shared.nodes.watched--;
  }
  readable() { return this.came.size > 0; }
  writable() { return false; }
  read(into) {
    if (this.came.size === 0) refuse(E.AGAIN);
    let at = 0;
    for (const id of this.came) {
      const text = encoder.encode(id + ' ');
      if (at + text.length > into.length) break;
      into.set(text, at);
      at += text.length;
      this.came.delete(id);
    }
    return at;
  }
  write() { refuse(E.BADF); }
  close() { for (const id of [...this.nodes.keys()]) this.unwatch(id); }
}
/** Tells of what programs of other hosts write in the file `node`, which they share, for as long as somebody watches it. */
async function heed(node) {
  if (node.heeded) return;
  node.heeded = true;
  const {bytes} = node;
  for (let seen = bytes.changes; node.watchers.size > 0;) {
    await Atomics.waitAsync(bytes.words, SHARED.changes, seen).value;
    seen = bytes.changes;
    node.names.tell(node);
  }
  node.heeded = false;
}

/** A port that a program listens at: its connections wait here until the program takes them. `policies` hold that program. */
class Listener {
  constructor(shared, port, most, policies) { Object.assign(this, {shared, port, most, policies, kind: 'stream', waiting: []}); }
  readable() { return this.waiting.length > 0; }
  writable() { return false; }
  read(into) { return encoder.encodeInto(String(this.port), into).written; }
  write() { refuse(E.BADF); }
  close() {
    this.shared.ports.delete(this.port);
    for (const stream of this.waiting) stream.close();
  }
}

function joined(parts) {
  const whole = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { whole.set(part, at); at += part.length; }
  return whole;
}

/** The browser's WebSocket to `url`, with its subprotocols after a `#`. What it gives goes to `stream`. */
export function webSocket(url, stream) {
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

webSocket.direct = true; // a WebSocket follows no redirect

/** One end of a pipe between two programs, closed with its last descriptor (`holders`): what is written to a pipe that none
 *  reads is refused, and what is read of one that none writes ends. A program that waits for room is told of none past
 *  `PIPE_MOST`, and a write past it pauses the program until there is room, but for one that asked not to wait, which is
 *  refused. Where the browser can pause none, the write is taken, up to `UNREAD_MOST`: most programs write with no wait, and
 *  their reader runs only while they wait. */
class PipeEnd {
  constructor(shared, pipe, side) { Object.assign(this, {shared, pipe, side, kind: 'stream', open: true, failed: 0, holders: 0}); }
  get unread() { return this.pipe.unread; }
  get ended() { return this.pipe.closed[this.side === 'reader' ? 'writer' : 'reader']; }
  readable() { return this.side === 'reader' && (this.unread > 0 || this.ended); }
  writable() { return this.side === 'writer' && (this.ended || this.unread < PIPE_MOST); }
  read(into) {
    const {pipe} = this;
    if (this.side !== 'reader') refuse(E.BADF);
    if (pipe.unread === 0) return this.ended ? 0 : refuse(E.AGAIN);
    let at = 0;
    while (at < into.length && pipe.chunks.length > 0) {
      const first = pipe.chunks[0], part = first.subarray(0, into.length - at);
      into.set(part, at);
      at += part.length;
      if (part.length === first.length) pipe.chunks.shift(); else pipe.chunks[0] = first.subarray(part.length);
    }
    pipe.unread -= at;
    this.shared.changed();
    return at;
  }
  write(bytes) {
    if (this.side !== 'writer') refuse(E.BADF);
    if (this.ended) refuse(E.PIPE);
    if (this.unread > UNREAD_MOST) refuse(E.AGAIN);
    if (bytes.length > 0) this.pipe.chunks.push(bytes);
    this.pipe.unread += bytes.length;
    this.shared.changed();
    return bytes.length;
  }
  back(bytes) { this.pipe.chunks.unshift(bytes); this.pipe.unread += bytes.length; this.shared.changed(); }
  close() { this.pipe.closed[this.side] = true; this.shared.changed(); }
}

/** Whether the path `at` is `above` or beneath it. */
const within = (at, above) => at === above || above === '/' || at.startsWith(above + '/');

/** The host and the port of `url`, as the browser reads them, so that what is checked is what is reached; null where they
 *  are not plain. `sent` is the URL as its handler is to have it. */
function reached(scheme, url) {
  const socket = scheme === 'ws' || scheme === 'wss', rest = url.slice(scheme.length + 1);
  if (!socket && !/^([a-z\d.-]+|\[[\da-f:.]+\]):\d+$/i.test(rest)) return null;
  let read;
  // An `http:` URL leaves out its own port, 80, and so does a `ws:` one.
  try { read = new URL(socket ? url : 'http://' + rest); } catch { return null; }
  if (read.username || read.password) return null;
  // One dot may end a name, and no part of it is empty: the browser takes `localhost..`.
  if (/\.\.|^\.?$/.test(read.hostname)) return null;
  const host = read.hostname.replace(/\.$/, ''), port = Number(read.port) || (scheme === 'wss' ? 443 : 80);
  return {host, port, sent: socket ? read.href : `${scheme}:${host}:${port}`};
}

/** Whether `path` is the database `of`, or what is beside it: SQLite's journal, its log and the index of that, and the locks of a volume's files (`cosmic.volume`). */
const beside = (path, of) => path.startsWith(of) && /^(-journal|-wal|-shm|-lock-[^\/]*)?$/.test(path.slice(of.length));
/** The address `url` in one form, for a comparison. */
const plain_url = url => reached(url.slice(0, url.indexOf(':')), url)?.sent ?? url;
/** The policy that a program gives for another. */
const policy_in = bytes => { try { return new Policy(decoder.decode(bytes)); } catch { return refuse(E.INVAL); } };
/** What limits a connection to `parts` of the server's files (internal/cosmic/ninep_parts.tl). */
function limit(parts) {
  const body = encoder.encode(parts.join('\0')), whole = new Uint8Array(12 + body.length);
  whole.set([255, 255, 255, 255, ...encoder.encode('only')]);
  new DataView(whole.buffer).setUint32(8, body.length, true);
  whole.set(body, 12);
  return whole;
}

/** What a program may do, with all that it starts, as `cosmic.sandbox` has it. `text` is JSON: `paths`, each `{path,
 *  letters}` with a real path, no link on it, and letters of `rwxc`, or `d` for a database that it may open, with what is beside it, and no letters take away what the directories above it give; `caps`, each the most that is left at a path and beneath it; `calls`, of `fork` and
 *  `fattr`; and `connect`, each `host:port`, where either may be `*`. The page may add to `connect` as the program runs.
 *  `mounts` is there for a program under a new root (`Directory.bind`), and then is all that it may connect to: each is a URL, `tcp:`, `unix:` or a
 *  WebSocket's, a line end, and the directory of the server's files that it is given, `/` for all. `unix:` also gives each socket beneath its path. Such a program may listen, and
 *  what this policy holds may connect there.
 *  A program may read its own file, `program`, whatever `paths` gives. A file is held by its path once links are followed. As on Linux, what a program is handed open stays as open as it
 *  was, and it may learn that a file is there, how long it is and where a link leads. */
export class Policy {
  constructor(text) {
    this.text = text;
    const {paths = [], caps = [], calls = [], connect = [], mounts = null, ...rest} = JSON.parse(text);
    const plain = ({path, letters}, of) => typeof path === 'string' && /^\/$|^(\/(?!\.\.?(\/|$))[^\/]+)+$/.test(path) && new RegExp(`^[${of}]*$`).test(letters);
    if (Object.keys(rest).length > 0 || !paths.every(one => plain(one, 'rwxcd')) || !caps.every(one => plain(one, 'rx'))
      || !calls.every(one => one === 'fork' || one === 'fattr') || ![...connect, ...(mounts ?? [])].every(one => typeof one === 'string')) throw new TypeError('no policy that a page holds: ' + text);
    Object.assign(this, {paths, caps, calls, connect, mounts: mounts?.map(one => { const at = one.indexOf('\n'); return {url: plain_url(one.slice(0, at)), part: one.slice(at + 1)}; })});
  }
  /** Whether it gives all of `letters` at `path`; `strictly`, by a grant of a directory above it. */
  gives(path, letters, strictly = false) {
    const covers = this.paths.filter(one => one.letters === '' && within(path, one.path));
    const given = this.paths.filter(one => within(path, one.path) && !(strictly && one.path === path) && !covers.some(other => other.path !== one.path && within(other.path, one.path)));
    const caps = this.caps.filter(one => within(path, one.path));
    if (this.paths.some(one => one.letters.includes('d') && beside(path, one.path)) && /^[rwc]*$/.test(letters)) return true;
    return [...letters].every(letter => given.some(one => one.letters.includes(letter)) && caps.every(one => one.letters.includes(letter)));
  }
  /** Whether what is at `path` may be made, removed or renamed: it holds no cap, and as a directory that is renamed, no grant. */
  changes(path, renamed = false) {
    return this.gives(path, 'c', true) && ![...this.caps, ...(renamed ? this.paths : [])].some(one => one.path !== path && within(one.path, path));
  }
  /** The directories that `mounts` gives of the server at `url`, which for a socket has its real path. */
  parts(url) {
    const at = plain_url(url);
    return this.mounts.filter(one => one.url === at || (at.startsWith('unix:') && one.url.startsWith('unix:') && within(at.slice(5), one.url.slice(5)))).map(one => one.part);
  }
  /** Whether it grants a connection to `host`, as the browser reads it, at `port`. `*` is every name and no address, and does not
   *  count where the host must be `named`. */
  reaches(host, port, named = false) {
    const bare = /^\[|^[\d.]+$|(^|\.)localhost$/.test(host);
    return this.connect.some(one => {
      const at = one.lastIndexOf(':'), name = one.slice(0, at), to = one.slice(at + 1);
      if (to !== '*' && Number(to) !== port) return false;
      return name === '*' ? !bare && !named : reached('tcp', `tcp:${name}:1`)?.host === host;
    });
  }
}

/** What each call is given, for a program in a worker of its own: `n` a number and `N` one of 64 bits; `s` the place and length of bytes that
 *  go in, and `b` of those that come back; a number the size of what comes back at one place; `w` and `r` a list of parts and how many, which go in
 *  or come back; `p` what poll_oneoff is given. A call that is not here is one that no host has. */
const SHAPES = {settle: [], wait: [], fd_close: ['n'], fd_renumber: ['n', 'n'], fd_fdstat_get: ['n', 24], fd_fdstat_set_flags: ['n', 'n'], fd_sync: ['n'], fd_datasync: ['n'],
  fd_advise: ['n', 'N', 'N', 'n'], fd_allocate: ['n', 'N', 'N'], fd_filestat_get: ['n', 64], fd_filestat_set_size: ['n', 'N'], fd_filestat_set_times: ['n', 'N', 'N', 'n'],
  path_filestat_set_times: ['n', 'n', 's', 'N', 'N', 'n'], fd_prestat_get: ['n', 8], fd_prestat_dir_name: ['n', 'b'], fd_seek: ['n', 'N', 'n', 8], fd_tell: ['n', 8],
  fd_read: ['n', 'r', 4], fd_pread: ['n', 'r', 'N', 4], fd_write: ['n', 'w', 4], fd_pwrite: ['n', 'w', 'N', 4], fd_readdir: ['n', 'b', 'N', 4],
  path_open: ['n', 'n', 's', 'n', 'N', 'N', 'n', 4], path_filestat_get: ['n', 'n', 's', 64], path_create_directory: ['n', 's'], path_remove_directory: ['n', 's'],
  path_unlink_file: ['n', 's'], path_rename: ['n', 's', 'n', 's'], path_symlink: ['s', 'n', 's'], path_readlink: ['n', 's', 'b', 4], poll_oneoff: ['p']};
/** How many bytes go with one call at most, and what stands beside them: a longer read or write is done in part. */
const CALL_MOST = 1 << 20, CALL_BESIDE = 1 << 16;

/** A program's worker, which runs this function's text alone. The program's calls go to its host: the bytes that they name are laid out in memory that
 *  both share, and the thread stands still until the host has answered. */
function seat() {
  let shapes, names, flags, words, bytes, memory, origin, program, shared, soon, most, saves, LEASE, leases;
  /** The files that this program has sought in, which are plain files; and those of them, by their descriptors, that are its own database, whose bytes are here. */
  const plain = new Set(), read_here = new Set();
  /** Where in `leases` that of a descriptor is. */
  const leased = new Map();
  /** The last seek, which the host is told of with the next call: `fd` is -1 for none. */
  const sought = {fd: -1, at: 0};
  // `late` counts the calls in a row that the host was late to take. After `LATE_MOST` nobody looks for `rest` ms, twice as long each time.
  const LATE_MOST = 16, REST_MS = 20;
  let late = 0, rest = REST_MS;
  // As `clock_time_get` of the host has it: one start for the clocks of all, and what the machine slept is not lost to the date.
  let slept = 0;
  const date = () => { const at = performance.timeOrigin + performance.now(); if (Math.abs(at + slept - Date.now()) > 20) slept = Date.now() - at; return at + slept; };
  const now = () => performance.now() + performance.timeOrigin - origin, idle = new Int32Array(new SharedArrayBuffer(4));
  const heap = () => new Uint8Array(memory.buffer), u32 = (at, value) => new DataView(memory.buffer).setUint32(at, value, true);
  const u64 = (at, value) => new DataView(memory.buffer).setBigUint64(at, BigInt(value), true);
  /** Has the host do `name`: what goes in is before `middle`, and what comes back after it up to `end`. */
  const asked = (name, values, middle, end) => {
    values.forEach((value, i) => { words[i] = BigInt(value); });
    flags[5] = sought.fd; words[11] = BigInt(sought.at); sought.fd = -1;
    flags[1] = 0; flags[2] = middle; flags[3] = end; flags[4] = names.indexOf(name);
    Atomics.store(flags, 0, 1);
    if (!Atomics.load(shared, 1)) postMessage(0);
    // An answer most often comes sooner than a thread that sleeps would wake. Where the host has not even taken several calls in a row by then,
    // other threads want the processors, and to look only takes them from the host: then nobody looks for a while.
    const start = now(), more = Atomics.load(shared, 2) - start;
    if (more <= 0 || more > most) {
      const until = start + soon;
      while (Atomics.load(flags, 0) && now() < until) for (let i = 0; i < 100 && Atomics.load(flags, 0); i++);
      if (!Atomics.load(flags, 0)) { late = 0; rest = REST_MS; }
      else if (Atomics.load(flags, 0) === 1 && ++late === LATE_MOST) { late = 0; Atomics.store(shared, 2, now() + rest); rest = Math.min(2 * rest, most); }
    }
    for (let state; (state = Atomics.load(flags, 0)) !== 0;) Atomics.wait(flags, 0, state);
    return flags[1];
  };
  const call = (name, given) => {
    const from = heap(), view = new DataView(memory.buffer), values = [], outs = [];
    let used = 0, i = 0, read = null;
    const room = size => { const at = used; used += (size + 7) & ~7; return at; };
    const put = (at, size) => { const to = room(size); bytes.set(from.subarray(at, at + size), to); return to; };
    /** Leaves room for `size` bytes that come back to `to`. */
    const back = (size, to, more) => { outs.push({size, to, at: values.length, more}); values.push(0); };
    for (const kind of shapes[name]) {
      const word = given[i++], one = Number(word) >>> 0;
      if (kind === 'n' || kind === 'N') values.push(word);
      else if (kind === 's') { const size = given[i++] >>> 0; if (size > bytes.length / 4) return 37; values.push(put(one, size), size); }
      else if (kind === 'b') { const size = Math.min(given[i++] >>> 0, 1 << 20); back(size, one); values.push(size); }
      else if (kind === 'p') { const to = given[1] >>> 0, count = given[2]; values.push(put(one, 48 * count)); back(32 * count, to); values.push(count); back(4, given[3] >>> 0); }
      else if (kind === 'w' || kind === 'r') {
        const parts = [], count = given[i++], list = room(8);
        let size = 0;
        for (let part = 0; part < count; part++) {
          const at = view.getUint32(one + 8 * part, true), length = Math.min(view.getUint32(one + 8 * part + 4, true), (1 << 20) - size);
          if (length) parts.push([at, length]);
          size += length;
        }
        values.push(list, size ? 1 : 0);
        const listed = at => new Uint32Array(bytes.buffer, bytes.byteOffset + list, 2).set([at, size]);
        if (kind === 'r') { read = {parts, list, size, listed}; continue; }
        let to = room(size);
        listed(to);
        for (const [at, length] of parts) { bytes.set(from.subarray(at, at + length), to); to += length; }
      } else back(kind, one);
    }
    const middle = used;
    for (const out of outs) values[out.at] = out.from = room(out.size);
    if (read) read.listed(read.from = room(read.size));
    const errno = asked(name, values, middle, used);
    if (errno) return errno;
    for (const {size, to, from: at} of outs) from.set(bytes.subarray(at, at + size), to);
    if (read) {
      let {from: at} = read, left = new DataView(memory.buffer).getUint32(outs[0].to, true);
      for (const [to, length] of read.parts) { const part = Math.min(length, left); from.set(bytes.subarray(at, at + part), to); at += part; left -= part; }
    }
    return 0;
  };
  /** Asks of the descriptors in as many calls as the shared memory needs. A clock is told of where nothing else is. */
  const polled = (list, to, count, at) => {
    const most = 8192;
    if (count <= most) return call('poll_oneoff', [list, to, count, at]);
    let total = 0, clock = null;
    for (let from = 0; from < count; from += most) {
      const errno = call('poll_oneoff', [list + 48 * from, to + 32 * total, Math.min(most, count - from), at]);
      if (errno) return errno;
      const came = new DataView(memory.buffer).getUint32(at, true), first = to + 32 * total;
      if (came === 1 && heap()[first + 10] === 0) clock ??= heap().slice(first, first + 32); else total += came;
    }
    if (total === 0 && clock) { heap().set(clock, to); total = 1; }
    u32(at, total);
    return 0;
  };
  /** A sleep holds this thread alone, and so does a wait for descriptors under a call of C: the host then says when to look again, as where the program
   *  gives the thread back. */
  const poll = (list, to, count, at) => {
    const view = new DataView(memory.buffer), fds = [];
    let until = Infinity;
    for (let one = list; one < list + 48 * count; one += 48) {
      const tag = view.getUint8(one + 8);
      if (tag !== 0) { fds.push([view.getUint32(one + 16, true), tag === 1 ? 1 : 2]); continue; }
      const given = Number(view.getBigUint64(one + 24, true)) / 1e6, away = view.getUint32(one + 16, true) === 0 ? date() - now() : 0;
      until = Math.min(until, view.getUint16(one + 40, true) & 1 ? given - away : now() + given);
    }
    if (fds.length === 0 && until > now()) Atomics.wait(idle, 0, 0, until - now());
    for (;;) {
      const errno = polled(list, to, count, at), came = new DataView(memory.buffer).getUint32(at, true);
      if (errno || fds.length === 0 || until <= now() || (came > 0 && heap()[to + 10] !== 0)) return errno;
      const size = 8 * fds.length, said = new DataView(bytes.buffer, bytes.byteOffset);
      said.setUint32(0, 16, true);
      said.setUint32(4, fds.length, true);
      said.setBigInt64(8, until === Infinity ? -1n : BigInt(Math.ceil(Math.max(0, until - now()) * 1e6)), true);
      fds.forEach(([fd, events], i) => { said.setInt32(16 + 8 * i, fd, true); said.setInt16(20 + 8 * i, events, true); });
      const broken = asked('wait', [], 16 + size, 16 + size);
      // TODO: a program that waits here cannot be saved, as its C stack is in no image: a save ends it after SAVE_MS.
      if (broken === saves) Atomics.wait(idle, 0, 0, 5);
      // A signal that a guard holds, as poll(2) says it.
      else if (broken) return broken;
    }
  };
  /** Most of what a program asks is to read somewhere in a file, so the seek waits for the read, which for the program's own database needs no host. */
  const seek = (fd, by, from, at) => {
    if (from !== 0 || by < 0n || !plain.has(fd)) {
      const errno = call('fd_seek', [fd, by, from, at]);
      if (!errno) plain.add(fd);
      return errno;
    }
    if (sought.fd !== -1 && sought.fd !== fd) asked('settle', [], 0, 0);
    sought.fd = fd; sought.at = Number(by);
    u64(at, by);
    return 0;
  };
  const read = (fd, list, count, at) => {
    if (sought.fd !== fd || !read_here.has(fd) || Atomics.load(shared, 0)) return call('fd_read', [fd, list, count, at]);
    const view = new DataView(memory.buffer), to = heap(), start = sought.at;
    for (let one = list; one < list + 8 * count; one += 8) {
      const part = program.subarray(sought.at, sought.at + view.getUint32(one + 4, true));
      to.set(part, view.getUint32(one, true));
      sought.at += part.length;
    }
    u32(at, sought.at - start);
    return 0;
  };
  const open = (...given) => {
    const errno = call('path_open', given);
    if (!errno && flags[6]) read_here.add(new DataView(memory.buffer).getUint32(given.at(-1), true));
    return errno;
  };
  const advise = (fd, at, length, advice) => {
    const place = leased.get(fd), [from, to] = advice === LEASE.take ? [LEASE.idle, LEASE.taken] : [LEASE.taken, LEASE.idle];
    if (advice !== LEASE.take && advice !== LEASE.give) return 0;
    if (place !== undefined) {
      if (Atomics.compareExchange(leases, place, from, to) === from) return LEASE.granted;
      leased.delete(fd);
      if (Atomics.load(leases, place) === LEASE.wanted) return 6;
    }
    const errno = advice === LEASE.take ? 6 : call('fd_advise', [fd, at, length, advice]);
    if (errno) return errno;
    // One that had this place before lost it.
    for (const [other, one] of leased) if (one === flags[7]) leased.delete(other);
    leased.set(fd, flags[7]);
    return LEASE.granted;
  };
  /** A descriptor that names nothing now, or something else. */
  const gone = (name, ...fds) => {
    const errno = call(name, fds);
    for (const fd of fds) { plain.delete(fd); read_here.delete(fd); leased.delete(fd); }
    return errno;
  };
  /** Gives the host the memory, but for the pages that hold only zeros. Nothing of the program is on the stack where it waits, so that is all of it. */
  const saved = () => {
    const page = 65536, all = heap(), held = [];
    for (let at = 0; at < all.length; at += page) {
      const words = new Int32Array(memory.buffer, at, page / 4);
      let i = 0;
      while (i < words.length && words[i] === 0) i++;
      if (i < words.length) held.push(at);
    }
    const kept = new Uint8Array(held.length * page);
    held.forEach((at, i) => kept.set(all.subarray(at, at + page), i * page));
    postMessage({image: {size: all.length, held, bytes: kept, read_here: [...read_here]}}, [kept.buffer]);
  };
  /** Has what `saved` gave in place: the program then waits for what it did, `left` ms at most. */
  const back = ({size, held, bytes: kept, read_here: read, left}, record) => {
    const page = 65536, first = memory.buffer.byteLength;
    if (size > first) memory.grow((size - first) / page);
    heap().fill(0, 0, first);
    held.forEach((at, i) => heap().set(kept.subarray(i * page, (i + 1) * page), at));
    if (program) for (const fd of read) read_here.add(fd);
    new DataView(memory.buffer).setBigInt64(record + 8, left === null ? -1n : BigInt(Math.round(left * 1e6)), true);
  };
  const run = async ({module, args, env, image}) => {
    const sizes = list => (count, size) => { u32(count, list.length); u32(size, list.reduce((sum, one) => sum + one.length, 0)); return 0; };
    const copy = list => (at, to) => { for (const one of list) { u32(at, to); heap().set(one, to); at += 4; to += one.length; } return 0; };
    const own = {args_sizes_get: sizes(args), args_get: copy(args), environ_sizes_get: sizes(env), environ_get: copy(env), sched_yield: () => 0, fd_advise: advise,
      clock_res_get: (clock, at) => { u64(at, 1000); return 0; },
      clock_time_get: (clock, precision, at) => { u64(at, clock === 0 ? BigInt(Math.round(date() * 1e3)) * 1000n : BigInt(Math.round(now() * 1e6))); return 0; },
      random_get: (at, length) => { for (let i = 0; i < length; i += 65536) crypto.getRandomValues(heap().subarray(at + i, at + Math.min(i + 65536, length))); return 0; },
      proc_exit: status => { throw {exit: status}; }, poll_oneoff: poll,
      fd_seek: seek, fd_read: read, path_open: open, fd_close: fd => gone('fd_close', fd), fd_renumber: (from, to) => gone('fd_renumber', from, to)};
    const calls = new Proxy(own, {get: (own, name) => own[name] ?? (shapes[name] ? (...given) => call(name, given) : () => 52)});
    const {exports} = await WebAssembly.instantiate(module, {wasi_snapshot_preview1: calls});
    memory = exports.memory;
    const record = exports.cosmic_wasm_waiting.value;
    let status = -1;
    if (image) back(image, record); else status = exports.cosmic_wasm_start();
    while (status === -1) {
      // The record of what it waits for, with its list after it.
      const view = new DataView(memory.buffer), list = view.getUint32(record, true), size = 8 * view.getUint32(record + 4, true);
      bytes.set(heap().subarray(record, record + 16));
      bytes.set(heap().subarray(list, list + size), 16);
      new Uint32Array(bytes.buffer, bytes.byteOffset, 1)[0] = list ? 16 : 0;
      if (asked('wait', [], 16 + size, 16 + size) === saves) { saved(); return new Promise(() => {}); }
      status = exports.cosmic_wasm_resume();
    }
    return status;
  };
  globalThis.onmessage = ({data}) => {
    ({shapes, origin, program, shared, soon, most, saves, LEASE, leases} = data);
    names = Object.keys(shapes); plain.clear(); read_here.clear(); leased.clear(); late = 0; rest = REST_MS;
    flags = new Int32Array(data.calls, 0, 8); words = new BigInt64Array(data.calls, 32, 12); bytes = new Uint8Array(data.calls, 128);
    const ends = exit => { if (sought.fd !== -1) asked('settle', [], 0, 0); postMessage({exit, size: memory.buffer.byteLength}); memory = null; };
    run(data).then(ends, error => error.exit === undefined ? postMessage({error: String(error.stack ?? error)}) : ends(error.exit));
  };
}
/** How long the host looks for the next call of a program once it has answered one, and the program for its answer, before each lets its thread go:
 *  to wake one takes several times what most calls do. With one processor each would keep it from the other. And how long the host answers with no
 *  turn for the page's own events. */
const SOON_MS = globalThis.navigator?.hardwareConcurrency === 1 ? 0 : 0.2, SERVES_MS = 4;
/** The longest that neither looks where threads want for processors. A time further on was told by a clock that went ahead. */
const REST_MOST_MS = 500;
/** The most memory that a program may have had for its worker to run another: the worker may hold that memory until it does. */
const KEPT_MOST = 64 << 20;
/** What a wait answers a program whose machine is saved. */
const SAVES = -1;
/** Which form an image of a machine has: another one is none. */
const IMAGE = 1;
/** Numbers for what several others name: `of(one)` is the place in `all` of what `tell` says of it. */
class Numbered {
  constructor(tell) { Object.assign(this, {tell, known: new Map(), all: []}); }
  of(one) {
    if (!this.known.has(one)) {
      const at = this.all.push(null) - 1;
      this.known.set(one, at);
      this.all[at] = this.tell(one);
    }
    return this.known.get(one);
  }
}
/** A worker that runs `text`, the same each time. */
let script;
const worker = text => new Worker(script ??= URL.createObjectURL(new Blob([text], {type: 'text/javascript'})));

/** The programs of one page or worker, which share its files: each is an instance of its own, and one runs while the
 *  others wait, but where each has a worker. */
class Processes {
  constructor() { Object.assign(this, {next: 2, table: new Map(), nodes: new Nodes(), mounts: [], inodes: 2 ** 40 + Math.floor(Math.random() * 2 ** 52), ports: new Map(), lives: new Set(), seats: new Set(), spares: [], locked: 0, began: null, runs: false, saving: false, origin: performance.timeOrigin}); }
  changed() { for (const one of this.table.values()) one.host?.changed(); }
  /** Answers what the programs that have a worker ask for. While `flags[1]` is set, none has to tell that it asks. Until the time in `flags[2]`
   *  it does not look for the next call (`asked` of `seat`). What waits for a turn of the event loop gets one at once where a call has woken or
   *  ended a program (`owed`), and else after `SERVES_MS`. */
  serve() {
    if (this.turning) return;
    const {flags} = this, all = () => { let any = false; for (const asks of this.seats) any = asks() || any; return any; };
    const start = performance.now(), more = Atomics.load(flags, 2) - (start + performance.timeOrigin - this.origin), soon = more <= 0 || more > REST_MOST_MS ? SOON_MS : 0;
    let now = start, last = start;
    this.owed = false;
    Atomics.store(flags, 1, 1);
    while (!this.owed && now - last < soon && now - start < SERVES_MS) {
      const any = all();
      now = performance.now();
      if (any) last = now;
    }
    this.turning = this.owed || now - start >= SERVES_MS;
    if (this.turning) {
      turn().then(() => { this.turning = false; this.serve(); });
      return;
    }
    Atomics.store(flags, 1, 0);
    // One that asked before it could see that.
    all();
  }
  /** What `pid` names of `parent`'s children: one, a group for a number below -1, any for -1. */
  of(parent, pid) {
    return [...this.table.values()].filter(one => one.parent === parent && (pid === -1 || (pid > 0 ? one.pid === pid : one.group === -pid)));
  }
  ended(one, code, signal) {
    if (one.status) return;
    one.status = {code, signal};
    one.host = null;
    for (const other of this.table.values()) {
      if (other.parent !== one.pid) continue;
      if (other.host && other.bound) other.host.stop(9);
      other.parent = 0;
      if (other.status) this.table.delete(other.pid);
    }
    if (one.parent === 0) this.table.delete(one.pid);
    this.changed();
  }
}

/** The bytes of a file in memory. */
class MemoryBytes {
  /** `changes`: how often they were written or cut. */
  constructor(bytes = new Uint8Array()) { this.bytes = bytes; this.size = bytes.length; this.changes = 0; }
  read(into, at) {
    const part = this.bytes.subarray(at, Math.min(at + into.length, this.size));
    into.set(part);
    return part.length;
  }
  write(from, at) {
    this.room(at + from.length);
    this.bytes.set(from, at);
    this.changes++;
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
    this.changes++;
    if (size < this.size) this.bytes.fill(0, size, this.size);
    this.size = size;
  }
  flush() {}
}
// How far on the next file that is read may lie, for those behind it to be read too, and the most files and bytes at once.
const NEAR = 16, AHEAD_FILES = 256, AHEAD_BYTES = 4 << 20;
/** Those of a Blob, which is read when something first asks for them: a program opens few of the files that it is given. This
 *  works in a worker alone. One that reads them in the order of `row`, a list of them all, as a search does, has the next ones read
 *  with it, since each reading takes far longer than its bytes do. */
export class BlobBytes extends MemoryBytes {
  constructor(blob, row) {
    super(); this.blob = blob; this.size = blob.size;
    if (row) { this.row = row; this.place = row.push(this) - 1; }
  }
  load() {
    if (!this.blob) return;
    const {row, place} = this, some = [this];
    if (row) {
      row.ahead = place > row.last && place - row.last <= NEAR ? Math.min(2 * row.ahead, AHEAD_FILES) : 1;
      let size = this.size;
      for (row.last = place; some.length < row.ahead && row.last + 1 < row.length; row.last++) {
        const next = row[row.last + 1];
        if (!next?.blob) continue;
        if ((size += next.size) > AHEAD_BYTES) break;
        some.push(next);
      }
    }
    const all = new Uint8Array(new FileReaderSync().readAsArrayBuffer(some.length > 1 ? new Blob(some.map(one => one.blob)) : this.blob));
    let at = 0;
    for (const one of some) { one.bytes = all.subarray(at, at += one.size); one.blob = null; if (row) row[one.place] = undefined; }
  }
  read(into, at) { this.load(); return super.read(into, at); }
  room(size) { this.load(); super.room(size); }
  resize(size) { if (size === 0 && this.blob) { this.blob = null; this.size = 0; } super.resize(size); }
}
/** All that a file holds. */
const whole = bytes => { const all = new Uint8Array(bytes.size); bytes.read(all, 0); return all; };
const memoryFiles = {create: () => new MemoryBytes(), move() {}, remove() {}, list: () => []};

// How long a program waits for one part.
const PART_MOST_MS = 60000;
/** The bytes of a file that comes in parts, which a program only reads: `index` says how they lie, and `parts` holds
 *  those that have come, each a Blob. A read of one that has not come loads it while the program waits, so this works
 *  in a worker alone. */
export class PartedBytes {
  /** `index` is the `index.json` of internal/build/page_parts.tl, with `url`, the folder of the parts; `say(text)` has why one is not
   *  to be had. */
  constructor({url, size, page, per, first, sha256, digests = []}, parts = [], say = console.error) {
    Object.assign(this, {url, size, page, per, sum: sha256, digests, parts: [...parts], say, places: partPlaces({size, page, first})});
  }
  /** Takes the part `number`, which has come. */
  take(number, blob) { this.parts[number] ??= blob; }
  /** The bytes of the part `number`. */
  long(number) { return Math.min(this.per, this.places.length - number * this.per) * this.page; }
  /** Where the part `number` is. Its digest is with it, or what keeps files by their addresses could give one of another program. */
  address(number) { return `${this.url}/${number}.wasm${this.digests[number] ? `?${this.digests[number]}` : ''}`; }
  part(number) {
    const part = this.parts[number];
    if (part instanceof Uint8Array) return part;
    const url = this.address(number), length = this.long(number);
    try {
      return this.parts[number] = part ? new Uint8Array(new FileReaderSync().readAsArrayBuffer(part)) : this.load(url, length);
    } catch (error) {
      this.say(`a part of cosmic did not load (${url}): ${error.message}\n`);
      // Not E.IO, which SQLite takes for a damaged file.
      refuse(E.AGAIN);
    }
  }
  /** The part at `url`, of `length` bytes. A second try goes past the browser's cache, which may hold what came broken. */
  load(url, length, again = false) {
    try {
      const request = new XMLHttpRequest();
      request.open('GET', url, false);
      request.responseType = 'arraybuffer';
      request.timeout = PART_MOST_MS;
      if (again) request.setRequestHeader('Cache-Control', 'no-cache');
      request.send();
      if (request.status !== 200) throw new Error(`the answer is ${request.status}`);
      if (request.response.byteLength !== length) throw new Error(`it has ${request.response.byteLength} bytes, not ${length}`);
      return new Uint8Array(request.response);
    } catch (error) {
      if (error.name === 'TimeoutError') throw new Error(`it did not come in ${PART_MOST_MS / 1000} s`);
      if (again) throw error;
      return this.load(url, length, true);
    }
  }
  read(into, at) {
    const end = Math.min(at + into.length, this.size);
    let done = 0;
    while (at + done < end) {
      const number = Math.floor((at + done) / this.page), within = (at + done) % this.page, place = this.places[number];
      const from = (place % this.per) * this.page + within, length = Math.min(this.page - within, end - at - done);
      into.set(this.part(Math.floor(place / this.per)).subarray(from, from + length), done);
      done += length;
    }
    return done;
  }
  write() { refuse(E.ROFS); }
  resize() { refuse(E.ROFS); }
  flush() {}
}
/** Where each page of a file lies among its parts: the pages `first` names lead, in that order, and the others follow
 *  in their own. */
export function partPlaces({size, page, first}) {
  const places = new Int32Array(Math.ceil(size / page)).fill(-1);
  let next = 0;
  for (const number of first) places[number] = next++;
  for (let number = 0; number < places.length; number++) if (places[number] < 0) places[number] = next++;
  return places;
}
// How many parts come at once.
const AT_ONCE = 6;
/** Loads the program that `cosmic pack --page` wrote in the folder at `url`, for a worker: `module`, its core, and
 *  `bytes`, its database, which a `Host` takes as a file, one for all its programs. It resolves once what a start reads
 *  has come, and `rest` of what it gives once the others have too. A part that did not come is loaded again when a program reads it. */
export async function loadProgram(url, say) {
  const got = async name => {
    const answer = await fetch(name);
    if (!answer.ok) throw new Error(`${name} did not load: the answer is ${answer.status}`);
    return answer;
  };
  let bytes, next = 0;
  const some = async to => {
    while (next < to) {
      const number = next++;
      const part = await got(bytes.address(number)).then(answer => answer.arrayBuffer()).catch(() => null);
      if (part?.byteLength === bytes.long(number)) bytes.take(number, new Uint8Array(part));
    }
  };
  const load = to => Promise.all(Array.from({length: AT_ONCE}, () => some(to)));
  const [module] = await Promise.all([got(`${url}/core.wasm`).then(answer => WebAssembly.compileStreaming(answer)), (async () => {
    const index = await (await got(`${url}/program/index.json`)).json();
    bytes = new PartedBytes({...index, url: `${url}/program`}, [], say);
    await load(index.start);
  })()]);
  return {module, bytes, rest: load(Math.ceil(bytes.places.length / bytes.per))};
}

// A file of the pool: two places for its header, written in turn so that one
// of them is whole at every moment, then its bytes. Each header
// and each block of the bytes is sealed: a nonce, what it holds, and a tag.
const HEADER = 4096, BYTES = 2 * HEADER, BLOCK = 4096, NONCE = 24, TAG = 16, SEAL = NONCE + TAG;
const FOR = {header: 0, block: 1, pool: 2, log: 3};
// How many blocks written wait for a commit, and how much a file grows at once at most.
const DIRTY_MOST = 1024, GROWTH_MOST = 2 ** 30;
// How long the log is from the start: so many blocks, and the words that say where they go.
const LOG = DIRTY_MOST * (BLOCK + SEAL) + 2 ** 18;
// How many blocks a pool holds opened, the last that were used, as to open one takes longer than all else of a read. The machine's disk
// is one file, of which the start of each program reads the same blocks. That is 8 MB at most.
const HELD_MOST = 2048;
// How much place in the storage the journal of a database takes at once, where there is as much, and keeps however short it is, over a
// new opening too: a full storage then still takes the next journal, without which SQLite could not even remove what fills it.
const ROOM = 2 ** 20;
// The image of a machine: its id and its size, then so many bytes at a time, each time sealed under a nonce that is their number.
const IMAGE_HEAD = 32, IMAGE_SLOT = 1 << 20;
const slotted = number => { const nonce = new Uint8Array(12); new DataView(nonce.buffer).setUint32(0, number, true); return nonce; };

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
// What a browser says of a file that another worker has open. The second is Safari's.
const FILE_IS_HELD = new Set(['NoModificationAllowedError', 'InvalidStateError']);

/** One file of the pool, `number` its name there. Each block of its bytes is sealed; the last is as long as what it holds. A block half
 *  written opens as none, so what is written waits in `dirty` until the pool commits it ([`PrivateFiles`]' `commit`). */
class PooledBytes {
  constructor(pool, number, handle) {
    // How long the file is, where in it ends what a commit wrote, and up to where what was accepted has its place: a commit in the
    // middle of a write leaves that.
    const length = handle.getSize();
    Object.assign(this, {pool, number, handle, turn: 0, place: 1, size: 0, length, kept: length, granted: 0, named: false, dirty: new Map()});
  }
  header(place) {
    const sealed = new Uint8Array(HEADER);
    if (this.handle.read(sealed, {at: place * HEADER}) < HEADER) return null;
    const block = this.pool.cipher.unseal(FOR.header, this.pool.id, 2 * this.number + place, sealed);
    if (!block) return null;
    const view = new DataView(block.buffer), length = view.getUint32(4, true);
    if (length === 0 || length > block.length - 8 || digest(block.subarray(4)) !== view.getUint32(0, true)) return null;
    return JSON.parse(decoder.decode(block.subarray(8, 8 + length)));
  }
  /** What the header says, the later of the two; null where neither can be read, or where a file with bytes has no
   *  name but that a header it cannot read may hold. */
  entry() {
    const headers = [this.header(0), this.header(1)];
    this.place = (headers[1]?.turn ?? -1) > (headers[0]?.turn ?? -1) ? 1 : 0;
    this.turn = headers[this.place]?.turn ?? 0;
    const entry = headers[this.place], other = 1 - this.place;
    if (entry && !entry.path && !headers[other] && this.handle.getSize() > BYTES && !this.blank(other)) return null;
    return entry;
  }
  blank(place) {
    const block = new Uint8Array(HEADER);
    this.handle.read(block, {at: place * HEADER});
    return block.every(byte => byte === 0);
  }
  /** Names the file, whose name is what the header says; no name is a spare. */
  name(entry) {
    this.pool.outdates();
    const turn = ++this.pool.turn, place = 1 - this.place, block = new Uint8Array(HEADER - SEAL), text = encoder.encode(JSON.stringify({...entry, turn}));
    if (text.length > block.length - 8) refuse(E.NAMETOOLONG);
    block.set(text, 8);
    const view = new DataView(block.buffer);
    view.setUint32(4, text.length, true);
    view.setUint32(0, digest(block.subarray(4)), true);
    // The place of the other header too: the name can then be taken off where the storage is full.
    if (this.length < BYTES) {
      this.handle.truncate(BYTES);
      this.length = BYTES;
    }
    this.put(this.pool.cipher.seal(FOR.header, this.pool.id, 2 * this.number + place, block), place * HEADER);
    this.handle.flush();
    Object.assign(this, {turn, place, named: 'path' in entry, path: entry.path});
  }
  put(bytes, at) { if (this.handle.write(bytes, {at}) !== bytes.length) refuse(E.NOSPC); }
  /** What the header holds beside the name: the mode, and the id that its blocks are sealed for; `begin` takes up what is of the bytes. */
  about() { return {mode: this.mode, id: Array.from(this.id)}; }
  begin(entry) {
    this.id = Uint8Array.from(entry?.id ?? crypto.getRandomValues(new Uint8Array(16)));
    this.length = this.handle.getSize();
    this.kept = this.written();
    this.granted = 0;
    this.trims(Math.max(this.kept, this.room));
    this.ends(this.kept);
  }
  /** Where the bytes that a commit wrote end: what `takes` took for others is zeros behind them, as no seal is. */
  written() {
    const whole = this.handle.getSize(), part = new Uint8Array(65536), step = BLOCK + SEAL;
    let end = whole;
    while (end > BYTES) {
      const from = Math.max(BYTES, end - part.length), got = part.subarray(0, end - from);
      this.handle.read(got, {at: from});
      let size = got.length;
      while (size > 0 && got[size - 1] === 0) size--;
      end = from + size;
      if (size > 0) break;
    }
    if (end === whole || end === BYTES) return end;
    // The seal itself may end with zeros: it is as long as it opens.
    const number = Math.floor((end - 1 - BYTES) / step), at = BYTES + number * step, sealed = new Uint8Array(Math.min(step, whole - at));
    this.handle.read(sealed, {at});
    for (let size = end - at; size <= sealed.length; size++) if (this.pool.cipher.unseal(FOR.block, this.id, number, sealed.subarray(0, size))) return at + size;
    return whole;
  }
  /** Takes the place of `size` bytes in the storage, and of the log, before any of them is accepted: a full one refuses here, and a
   *  commit has what it needs. */
  takes(size) {
    const end = this.end(size);
    if (end > this.length) {
      this.pool.logs();
      // More than that at once, where there is more: each time is a call of the system.
      for (const length of [Math.max(this.room, Math.min(2 * end, end + 2 ** 18)), end]) try {
        this.handle.truncate(length);
        this.length = length;
        break;
      } catch (error) { if (length === end || error.name !== 'QuotaExceededError') throw error; }
    }
    this.granted = Math.max(this.granted, end);
  }
  /** Where the place ends that the file keeps, however short it is. */
  get room() { return this.path?.endsWith('-journal') ? BYTES + ROOM : 0; }
  /** Lets go of the place behind `length`. */
  trims(length) { if (this.length > length) this.handle.truncate(this.length = length); }
  /** Takes the size of a file that ends at `end`. */
  ends(end) {
    const raw = Math.max(0, end - BYTES);
    this.size = Math.floor(raw / (BLOCK + SEAL)) * BLOCK + Math.max(0, raw % (BLOCK + SEAL) - SEAL);
  }
  /** Lets go of every byte, for good before the file has another name. */
  empty() {
    if (this.handle.getSize() > BYTES) {
      this.handle.truncate(BYTES);
      this.handle.flush();
    }
    this.size = 0;
    this.length = this.kept = BYTES;
    this.granted = 0;
    this.pool.forget(this);
    this.dirty.clear();
    this.pool.dirty.delete(this);
    this.pool.logged = this.pool.logged.filter(one => one.bytes !== this);
  }
  /** Where the blocks of the first `size` bytes end in the file. */
  end(size = this.size) { return BYTES + size + Math.ceil(size / BLOCK) * SEAL; }
  load(number) {
    const dirty = this.dirty.get(number);
    if (dirty) return dirty;
    const held = this.pool.recent(this, number);
    if (held) return held;
    const length = Math.min(BLOCK, this.size - number * BLOCK);
    if (length <= 0) return new Uint8Array();
    const sealed = new Uint8Array(length + SEAL);
    const got = this.handle.read(sealed, {at: BYTES + number * (BLOCK + SEAL)});
    const bytes = got === sealed.length ? this.pool.cipher.unseal(FOR.block, this.id, number, sealed) : null;
    if (!bytes) refuse(E.IO);
    this.pool.hold(this, number, bytes);
    return bytes;
  }
  store(number, bytes) {
    this.dirty.set(number, bytes);
    this.pool.dirty.add(this);
    this.size = Math.max(this.size, number * BLOCK + bytes.length);
    if (++this.pool.waiting > DIRTY_MOST && !this.pool.gathers) this.pool.commit();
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
    if (at + from.length > this.size + GROWTH_MOST) refuse(E.NOSPC);
    this.takes(at + from.length);
    if (at > this.size) this.resize(at);
    let done = 0;
    while (done < from.length) {
      const number = Math.floor((at + done) / BLOCK), to = (at + done) % BLOCK;
      const part = from.subarray(done, done + BLOCK - to), held = Math.min(BLOCK, this.size - number * BLOCK);
      const bytes = new Uint8Array(Math.max(held, to + part.length));
      if (to > 0 || part.length < held) bytes.set(this.load(number));
      bytes.set(part, to);
      this.store(number, bytes);
      done += part.length;
    }
    return done;
  }
  resize(size) {
    if (size > this.size + GROWTH_MOST) refuse(E.NOSPC);
    this.takes(size);
    if (size < this.size) {
      this.granted = this.end(size);
      const number = Math.floor(size / BLOCK), kept = size % BLOCK > 0 ? this.load(number).slice(0, size % BLOCK) : null;
      for (const at of this.dirty.keys()) if (at >= number) this.dirty.delete(at);
      this.pool.forget(this, number);
      this.size = size;
      this.pool.dirty.add(this);
      if (kept) this.store(number, kept);
    }
    // A hole is written as zeros, sealed: one left would open as no block does.
    while (this.size < size) {
      const last = Math.floor(this.size / BLOCK), bytes = new Uint8Array(Math.min(BLOCK, size - last * BLOCK));
      if (this.size % BLOCK > 0) bytes.set(this.load(last));
      this.store(last, bytes);
    }
  }
  flush() { this.pool.commit(); }
  /** Puts sealed blocks, `[number, bytes]`, in their places in a file that ends at `end`. */
  place_blocks(blocks, end) {
    if (this.kept > end && end < this.room && this.granted <= this.room) {
      // Zeros over the bytes, not a cut and a new length, which a full storage could refuse.
      this.trims(this.room);
      this.put(new Uint8Array(Math.min(this.kept, this.length) - end), end);
    } else if (this.kept > end) {
      this.handle.truncate(end);
      if (this.granted > end) this.handle.truncate(this.granted);
      this.length = Math.max(end, this.granted);
    }
    this.kept = end;
    this.length = Math.max(this.length, end);
    // Blocks that follow one another go in one write: each is a request to the browser's own process, which takes far longer than its bytes do.
    const row = blocks.toSorted(([one], [other]) => one - other);
    for (let from = 0, next; from < row.length; from = next) {
      next = from + 1;
      while (next < row.length && row[next][0] === row[next - 1][0] + 1) next++;
      this.put(joined(row.slice(from, next).map(([, sealed]) => sealed)), BYTES + row[from][0] * (BLOCK + SEAL));
    }
    this.handle.flush();
  }
}

/** Files that outlive the page, in the browser's private storage of its origin. The browser opens a file there only
 *  while the thread is free, and a program opens one at any time, so this keeps a pool of open files and names them in
 *  their first bytes. One worker at a time has a pool: a second is refused. */
export class PrivateFiles {
  /** Opens the pool `name`, or makes it. It holds `spare` files ready: as many can a program make, directories
   *  included, before it waits once. Where a page is loaded again, the browser lets go of the files of the worker before a
   *  moment later: they are waited for, `wait` milliseconds at most.
   *
   *  The pool is sealed with `key`, 32 bytes, by the cipher of `module`, a compiled cosmic program: names and bytes
   *  are read and changed with that key alone, and a changed byte is an I/O error. What it does not hide is how many
   *  files there are and how long each is. What it does not notice is an older copy of a file or a part of one put back
   *  in its place, or a file cut short.
   *
   *  `measure({kind: 'commit', at, ms, bytes})` hears of each commit: when it began, how long it took, and how much it wrote. */
  static async open(name, {key, module, spare = 32, wait = 0, measure}) {
    const files = new PrivateFiles();
    Object.assign(files, {title: name, measure, imaged: false, until: performance.now() + wait, most: spare, spare: [], named: new Map(), damaged: [], handles: [], held: new Map(), logged: [], turn: 0, waiting: 0, ready: false, gathers: false, closed: false,
      cipher: await Cipher.open(key, module), dirty: new Set()});
    files.sealer = await crypto.subtle.importKey('raw', key, 'HKDF', false, ['deriveKey']);
    const root = await navigator.storage.getDirectory();
    files.directory = await root.getDirectoryHandle(name, {create: true});
    try {
      // The file `pool` first: who has it has the pool, and what is listed after it stays so.
      const mark = await files.handle('pool'), numbers = [];
      for await (const [at] of files.directory.entries()) if (/^\d+$/.test(at)) numbers.push(Number(at)); else if (at === 'image') files.image = await files.handle(at);
      files.count = numbers.reduce((most, at) => Math.max(most, at + 1), 0);
      files.check(mark, numbers.length > 0);
      files.log = await files.handle('log');
      files.imaged = files.image?.getSize() > 0;
      // Where the storage is full, the first write that needs more of it asks again.
      try { files.logs(); } catch (error) { if (error.name !== 'QuotaExceededError') throw error; }
      const found = [];
      // All at once, as the browser takes a while for each.
      for (const bytes of await Promise.all(numbers.map(number => files.pooled(number)))) {
        found.push([bytes, bytes.entry()]);
        files.turn = Math.max(files.turn, bytes.turn);
      }
      files.replay(found);
      for (const [bytes, entry] of found) files.take(bytes, entry);
      files.recall();
      await files.refill();
    } catch (error) {
      files.close();
      throw error;
    }
    return files;
  }
  async handle(name) {
    const file = await this.directory.getFileHandle(String(name), {create: true});
    let handle;
    while (!handle) try { handle = await file.createSyncAccessHandle(); } catch (error) {
      if (!FILE_IS_HELD.has(error.name)) throw error;
      if (performance.now() > this.until) throw new Error(`the files "${this.title}" are open in another tab or worker: close it, then load this page again`, {cause: error});
      await new Promise(done => setTimeout(done, 20));
    }
    if (this.closed) {
      handle.close();
      throw new Error(`the files "${this.title}" were closed`);
    }
    this.handles.push(handle);
    return handle;
  }
  /** Has the log as long as a commit needs. */
  logs() {
    if (this.ready) return;
    if (this.log.getSize() < LOG) this.log.truncate(LOG);
    this.ready = true;
  }
  async pooled(number) { return new PooledBytes(this, number, await this.handle(number)); }
  /** Holds the pool to the key it was made with: its file `pool` is the pool's id, sealed. */
  check(mark, used) {
    const sealed = new Uint8Array(mark.getSize()), files = `the files "${this.title}"`;
    mark.read(sealed, {at: 0});
    if (sealed.length > 0) {
      this.id = this.cipher.unseal(FOR.pool, NO_ID, 0, sealed);
      if (this.id) return;
      if (used) throw new Error(`${files} were sealed with another key`);
      mark.truncate(0);
    }
    if (used) throw new Error(`${files} have no mark of a key`);
    this.id = crypto.getRandomValues(new Uint8Array(16));
    mark.write(this.cipher.seal(FOR.pool, NO_ID, 0, this.id), {at: 0});
    mark.flush();
  }
  take(bytes, entry) {
    if (!entry && bytes.handle.getSize() > BYTES) {
      // Bytes with no header are no cut-off write of this pool's: they are left as they are.
      this.damaged.push(bytes.number);
      console.error(`cosmic: file ${bytes.number} of "${this.title}" is damaged: neither copy of its name can be read`);
      return;
    }
    if (!entry?.path) {
      bytes.empty();
      this.spare.push(bytes);
      return;
    }
    Object.assign(bytes, {kind: entry.kind, mode: entry.mode, path: entry.path, named: true});
    bytes.begin(entry);
    // A rename onto a file ends with two of the name when it is cut off: the later one holds.
    const other = this.named.get(entry.path);
    if (other && other.turn > bytes.turn) {
      this.release(bytes);
      return;
    }
    if (other) this.release(other);
    this.named.set(entry.path, bytes);
  }
  release(bytes) {
    if (bytes.named) bytes.name({});
    bytes.empty();
    this.spare.push(bytes);
  }
  /** Makes the spare files, all at once: several programs that wait ask for them at a time. */
  refill() {
    return this.filling ??= Promise.all(Array.from({length: Math.max(0, this.most - this.spare.length)}, async () => { this.spare.push(await this.pooled(this.count++)); })).finally(() => { this.filling = null; });
  }
  get low() { return this.spare.length < this.most / 2; }
  create(path, kind, mode) {
    const bytes = this.spare.at(-1) ?? refuse(E.NOSPC);
    Object.assign(bytes, {kind, mode});
    bytes.begin();
    bytes.name({path, kind, ...bytes.about()});
    this.spare.pop();
    this.named.set(path, bytes);
    return bytes;
  }
  chmod(bytes, mode) {
    if (bytes.mode === mode) return;
    bytes.mode = mode;
    if (bytes.named) bytes.name({path: bytes.path, kind: bytes.kind, ...bytes.about()});
  }
  move(bytes, from, to) {
    this.commit();
    bytes.name({path: to, kind: bytes.kind, ...bytes.about()});
    this.named.delete(from);
    this.named.set(to, bytes);
  }
  /** Takes the name off now; the bytes stay until `release`, for a program that has the file open. */
  remove(bytes, path) {
    // What went before it is kept before it. A full disk keeps nothing, and this may be what makes room.
    try { this.commit(); } catch { /* the next sync says so */ }
    bytes.name({});
    if (this.named.get(path) === bytes) this.named.delete(path);
  }
  /** The block `number` of `bytes`, where it is held opened. */
  recent(bytes, number) {
    const key = bytes.number * 2 ** 32 + number, block = this.held.get(key);
    // The one used last is the last to go.
    if (block) this.hold(bytes, number, block);
    return block;
  }
  hold(bytes, number, block) {
    const key = bytes.number * 2 ** 32 + number;
    this.held.delete(key);
    this.held.set(key, block);
    if (this.held.size > HELD_MOST) this.held.delete(this.held.keys().next().value);
  }
  /** Lets go of the blocks of `bytes` from the one of `number` on. */
  forget(bytes, number = 0) {
    const first = bytes.number * 2 ** 32;
    for (const key of this.held.keys()) if (key >= first + number && key < first + 2 ** 32) this.held.delete(key);
  }
  /** Puts what was written to the files in place, all of it or none, whenever the machine stops: it is written to
   *  the file `log` first, and an opening that finds a whole log there writes it in place again. The log says where
   *  each block goes, and in a file of which id, so that one made since is left alone. */
  commit() {
    if (!this.dirty.size) return;
    const start = Date.now(), began = performance.now();
    this.outdates();
    // A log whose blocks are not all in place yet is the only whole copy of them, and stays until they are.
    this.settle();
    const files = [...this.dirty].map(bytes => ({bytes, end: bytes.end(),
      blocks: [...bytes.dirty].map(([number, block]) => [number, this.cipher.seal(FOR.block, bytes.id, number, block)])}));
    const words = encoder.encode(JSON.stringify(files.map(({bytes, end, blocks}) =>
      ({number: bytes.number, id: Array.from(bytes.id), end, blocks: blocks.map(([number, sealed]) => [number, sealed.length])}))));
    const parts = [new Uint8Array(4)];
    for (let at = 0; at < words.length; at += BLOCK) parts.push(this.cipher.seal(FOR.log, this.id, at, words.subarray(at, at + BLOCK)));
    new DataView(parts[0].buffer).setUint32(0, words.length, true);
    for (const {blocks} of files) for (const [, sealed] of blocks) parts.push(sealed);
    const log = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
    let at = 0;
    for (const part of parts) { log.set(part, at); at += part.length; }
    if (this.log.write(log, {at: 0}) !== log.length) refuse(E.NOSPC);
    this.log.flush();
    this.logged = files;
    this.settle();
    for (const {bytes} of files) {
      for (const [number, block] of bytes.dirty) this.hold(bytes, number, block);
      bytes.dirty.clear();
    }
    this.dirty.clear();
    this.waiting = 0;
    this.measure?.({kind: 'commit', at: start, ms: performance.now() - began, bytes: log.length});
  }
  /** Writes the blocks of the log in place. */
  settle() {
    for (const {bytes, end, blocks} of this.logged) bytes.place_blocks(blocks, end);
    this.logged = [];
  }
  /** Reads the log a stop left, whole or not at all, and writes its blocks in place. */
  replay(found) {
    const log = new Uint8Array(this.log.getSize()), words = [];
    if (log.length < 4 || this.log.read(log, {at: 0}) !== log.length) return;
    const length = new DataView(log.buffer).getUint32(0, true);
    if (length === 0) return;
    let at = 4;
    for (let done = 0; done < length; done += BLOCK) {
      const size = Math.min(BLOCK, length - done) + SEAL, part = this.cipher.unseal(FOR.log, this.id, done, log.subarray(at, at + size));
      if (!part) return;
      words.push(...part);
      at += size;
    }
    const files = JSON.parse(decoder.decode(Uint8Array.from(words)));
    for (const file of files) {
      file.id = Uint8Array.from(file.id);
      file.blocks = file.blocks.map(([number, size]) => { at += size; return [number, log.subarray(at - size, at)]; });
      if (!file.blocks.every(([number, sealed]) => this.cipher.unseal(FOR.block, file.id, number, sealed))) return;
    }
    for (const {number, id, end, blocks} of files) {
      const [bytes, entry] = found.find(([one]) => one.number === number) ?? [];
      if (!entry?.id || !id.every((byte, i) => byte === entry.id[i])) continue;
      // Before `take`, as its room goes by its name.
      bytes.path = entry.path;
      this.logged.push({bytes, end, blocks});
    }
    // A full disk may refuse them: they are then read from here ([`recall`]), and a later commit tries again.
    try { this.settle(); } catch { /* as said */ }
  }
  /** Takes the blocks of a log that are not in place as written and not yet kept. */
  recall() {
    for (const {bytes, end, blocks} of this.logged) {
      for (const [number, sealed] of blocks) bytes.dirty.set(number, this.cipher.unseal(FOR.block, bytes.id, number, sealed));
      bytes.ends(end);
      this.dirty.add(bytes);
    }
  }
  /** Lets go of the image of a machine, once a file is not as it was then: a program that went on from it would hold what the files do not. */
  outdates() {
    if (!this.imaged) return;
    this.image.truncate(0);
    this.image.flush();
    this.imaged = false;
  }
  /** The key of the image `id`, which no other has. */
  key(id) { return crypto.subtle.deriveKey({name: 'HKDF', hash: 'SHA-256', salt: id, info: encoder.encode('image')}, this.sealer, {name: 'AES-GCM', length: 256}, false, ['encrypt', 'decrypt']); }
  /** Keeps `parts`, a list of bytes, as the image of a machine ([`Host.save`]): 1 MB after the other, each sealed. It is not flushed, as one that a stop cut
   *  short opens as none. Returns false where the storage has no space for it. */
  async keep(parts) {
    const id = crypto.getRandomValues(new Uint8Array(16)), head = new Uint8Array(IMAGE_HEAD), key = await this.key(id), words = encoder.encode(JSON.stringify(parts.map(part => part.length)));
    const size = 4 + parts.reduce((sum, part) => sum + part.length, words.length), sealing = [];
    head.set(id); new DataView(head.buffer).setFloat64(16, size, true);
    let slot = new Uint8Array(Math.min(IMAGE_SLOT, size)), used = 0, number = 0;
    const put = bytes => {
      for (let done = 0; done < bytes.length;) {
        const some = bytes.subarray(done, done + slot.length - used);
        slot.set(some, used); used += some.length; done += some.length;
        if (used < slot.length) return;
        const at = number++;
        sealing.push(crypto.subtle.encrypt({name: 'AES-GCM', iv: slotted(at), additionalData: head}, key, slot).then(sealed => {
          if (this.image.write(new Uint8Array(sealed), {at: IMAGE_HEAD + at * (IMAGE_SLOT + TAG)}) !== sealed.byteLength) refuse(E.NOSPC);
        }));
        slot = new Uint8Array(Math.min(IMAGE_SLOT, Math.max(0, size - number * IMAGE_SLOT))); used = 0;
      }
    };
    try {
      this.image ??= await this.handle('image');
      this.image.truncate(0);
      this.imaged = true;
      put(new Uint8Array(new Uint32Array([words.length]).buffer)); put(words); parts.forEach(put);
      await Promise.all(sealing);
      this.image.write(head, {at: 0});
      return true;
    } catch (error) {
      await Promise.allSettled(sealing);
      this.outdates();
      if (error.errno === E.NOSPC || error.name === 'QuotaExceededError') return false;
      throw error;
    }
  }
  /** The parts that were kept, or null. They are gone from the storage then: a machine goes on from an image once. */
  async takes() {
    const head = new Uint8Array(IMAGE_HEAD);
    if (!this.imaged || this.image.read(head, {at: 0}) < head.length) { this.outdates(); return null; }
    try {
      const size = new DataView(head.buffer).getFloat64(16, true), key = await this.key(head.subarray(0, 16));
      if (!(size > 0 && size <= this.image.getSize())) return null;
      const all = new Uint8Array(size);
      await Promise.all(Array.from({length: Math.ceil(size / IMAGE_SLOT)}, async (_, number) => {
        const sealed = new Uint8Array(Math.min(IMAGE_SLOT, size - number * IMAGE_SLOT) + TAG);
        this.image.read(sealed, {at: IMAGE_HEAD + number * (IMAGE_SLOT + TAG)});
        all.set(new Uint8Array(await crypto.subtle.decrypt({name: 'AES-GCM', iv: slotted(number), additionalData: head}, key, sealed)), number * IMAGE_SLOT);
      }));
      let at = 4 + new DataView(all.buffer).getUint32(0, true);
      return JSON.parse(decoder.decode(all.subarray(4, at))).map(length => all.slice(at, at += length));
    } catch (error) {
      // One that a stop cut short, or that was changed.
      if (error.name !== 'OperationError') throw error;
      return null;
    } finally { this.outdates(); }
  }
  list() { return [...this.named].map(([path, bytes]) => ({path, kind: bytes.kind, mode: bytes.mode, bytes})); }
  /** Lets go of the pool, for another worker to open. */
  close() {
    try { this.commit(); } finally {
      this.closed = true;
      for (const handle of this.handles) handle.close();
    }
  }
}

/** `list`, locks of a file, with one more for `owner` on the bytes from `start` to `end`: `w` alone, `r` shared, `u` none, and
 *  `q` only asks for one alone. A process has a number above 0 as an owner, and an open file, for flock(2), one below. */
export function locked(list, owner, kind, start, end) {
  const apart = lock => lock.end <= start || lock.start >= end;
  if (kind !== 'u' && list.some(lock => lock.owner !== owner && lock.owner > 0 === owner > 0 && !apart(lock) && (kind !== 'r' || lock.alone))) refuse(E.AGAIN);
  if (kind === 'q') return list;
  const next = list.flatMap(lock => lock.owner !== owner || apart(lock) ? [lock]
    : [{...lock, end: start}, {...lock, start: end}].filter(part => part.start < part.end));
  if (kind !== 'u') next.push({owner, alone: kind === 'w', start, end});
  return next;
}
// The bytes of a file in shared memory: the header, then the bytes. Its first words are the size, the count of changes, who has the
// tables and which of the two is in force; behind them lie the tables of locks, and a bit for each block that is here, and for each
// that the storage does not have yet.
const SHARED = {size: 0, changes: 2, turn: 3, table: 4}, LOCKS = 64, HOLDER = 2 ** 30, PENDING = 0x40000000, LOCK_WORDS = 1 + 4 * LOCKS, SHARED_BLOCK = 16384;
/** The bytes of a file that programs in several workers read and write at a time, with their locks, in memory that all of them
 *  have. The worker that keeps the file makes them with `hold`, out of the bytes that it has; another takes `message` of them and has
 *  the same by `from`. A block comes from the storage when one first reads it, which the holder does: another worker has it do so
 *  by `ask`, a function that gives the holder's `answer` its words, waits, and returns what that did. */
export class SharedBytes {
  static hold(bytes, {most = 2 ** 32} = {}) {
    const blocks = Math.ceil(most / SHARED_BLOCK), bits = Math.ceil(blocks / 32), tables = 32 + 16 * LOCK_WORDS;
    const start = Math.ceil((tables + 8 * bits) / SHARED_BLOCK) * SHARED_BLOCK;
    const memory = new SharedArrayBuffer(start + bytes.size, {maxByteLength: start + most});
    const shared = new SharedBytes({memory, start, bits, stored: bytes.size});
    Object.assign(shared, {bytes, gone: new Set()});
    Atomics.store(shared.longs, 0, BigInt(bytes.size));
    return shared;
  }
  static from(message, ask) { return Object.assign(new SharedBytes(message), {ask}); }
  constructor(message) {
    const {memory, start, bits} = message, tables = 32 + 16 * LOCK_WORDS;
    Object.assign(this, {message, memory, words: new Int32Array(memory, 0, 8), longs: new BigInt64Array(memory, 0, tables / 8), here: new Int32Array(memory, tables, bits),
      dirty: new Int32Array(memory, tables + 4 * bits, bits), data: new Uint8Array(memory, start)});
  }
  get size() { return Number(Atomics.load(this.longs, 0)); }
  get changes() { return Atomics.load(this.words, SHARED.changes); }
  changed() { Atomics.add(this.words, SHARED.changes, 1); Atomics.notify(this.words, SHARED.changes); }
  /** Has the stored blocks of the bytes from `from` to `to` here. */
  need(from, to) {
    const last = Math.min(to, this.message.stored);
    for (let block = Math.floor(from / SHARED_BLOCK); block * SHARED_BLOCK < last; block++) {
      if (Atomics.load(this.here, block >> 5) & (1 << (block & 31))) continue;
      if (this.bytes) this.load(block); else this.ask({load: block});
    }
  }
  /** What the holder does for another worker: it brings a block and some that follow, or keeps what was written, for the process
   *  `flush`. It returns whether that is done: a program that writes a database now holds up the second, until it is through. */
  answer({load, flush}) {
    if (load !== undefined) this.need(load * SHARED_BLOCK, (load + 16) * SHARED_BLOCK);
    return flush === undefined || (this.keep?.(flush) ?? true);
  }
  load(block) {
    const at = block * SHARED_BLOCK, bytes = new Uint8Array(Math.min(SHARED_BLOCK, this.message.stored - at));
    this.bytes.read(bytes, at);
    this.data.set(bytes, at);
    Atomics.or(this.here, block >> 5, 1 << (block & 31));
  }
  mark(from, to) { for (let block = Math.floor(from / SHARED_BLOCK); block * SHARED_BLOCK < to; block++) Atomics.or(this.dirty, block >> 5, 1 << (block & 31)); }
  read(into, at) {
    const end = Math.min(at + into.length, this.size);
    if (end <= at) return 0;
    this.need(at, end);
    into.set(this.data.subarray(at, end));
    return end - at;
  }
  write(from, at) {
    const end = at + from.length;
    this.room(end);
    this.need(at, end);
    // Marked on both sides, as the holder may take the marks, or this worker may be ended, in between.
    this.mark(at, end);
    this.data.set(from, at);
    for (let size = this.size; size < end; size = this.size) Atomics.compareExchange(this.longs, 0, BigInt(size), BigInt(end));
    this.mark(at, end);
    this.changed();
    return from.length;
  }
  room(size) {
    const wanted = this.message.start + size;
    while (this.memory.byteLength < wanted) {
      try { this.memory.grow(Math.min(this.memory.maxByteLength, Math.max(wanted, this.memory.byteLength + (1 << 20)))); } catch {
        // Another worker may have made it longer meanwhile.
        if (wanted > this.memory.maxByteLength || this.memory.byteLength < wanted) refuse(E.NOSPC);
      }
    }
  }
  resize(size) {
    const before = this.size;
    this.room(size);
    if (size < before) {
      this.need(size, before);
      this.data.fill(0, size, before);
    }
    Atomics.store(this.longs, 0, BigInt(size));
    this.mark(Math.min(size, before), Math.max(size, before));
    this.changed();
  }
  /** Has the storage take what the process `pid` wrote. The holder cannot wait for a program of another worker that writes. */
  flush(pid = 0) {
    if (!this.ask) { if (!this.answer({flush: pid})) refuse(E.BUSY); } else while (!this.ask({flush: pid})) Atomics.wait(this.words, SHARED.changes, this.changes, 1);
  }
  /** Hands what changed to the bytes this holds. */
  save() {
    if (this.size < this.bytes.size) this.bytes.resize(this.size);
    for (let word = 0; word * 32 * SHARED_BLOCK < this.size; word++) {
      if (!Atomics.load(this.dirty, word)) continue;
      // The size is read after the marks are taken: a block past it is one that a program is adding, and stays marked.
      const bits = Atomics.exchange(this.dirty, word, 0), size = this.size;
      let left = bits;
      try {
        for (let bit = 0; bit < 32; bit++) {
          const at = (32 * word + bit) * SHARED_BLOCK;
          if (!(bits & (1 << bit)) || at >= size) continue;
          this.bytes.write(this.data.slice(at, Math.min(at + SHARED_BLOCK, size)), at);
          left &= ~(1 << bit);
        }
      } finally { if (left) Atomics.or(this.dirty, word, left); }
    }
    const size = this.size;
    if (size > this.bytes.size) this.bytes.resize(size);
  }
  /** Runs `work` on the locks, a list, while no other worker has them, and puts what it returns in their place.
   *  A worker that is ended in between leaves the ones before, and its turn ends with [`ended`], which the holder calls. So the
   *  holder does not wait for long: it is refused, as by a lock. */
  locks(pid, work) {
    for (let who, waits = 0; (who = Atomics.compareExchange(this.words, SHARED.turn, 0, pid)) !== 0; waits++) {
      if (this.bytes && waits === 20) refuse(E.AGAIN);
      Atomics.wait(this.words, SHARED.turn, who, 1);
    }
    try {
      const table = Atomics.load(this.words, SHARED.table), at = 4 + table * LOCK_WORDS, list = [];
      for (let i = 0; i < Number(this.longs[at]); i++) {
        const [owner, alone, start, end] = this.longs.subarray(at + 1 + 4 * i, at + 5 + 4 * i);
        list.push({owner: Number(owner), alone: alone === 1n, start: Number(start), end: Number(end)});
      }
      const next = work(this.gone?.size ? list.filter(lock => !this.gone.has(lock.owner)) : list);
      if (next.length > LOCKS) refuse(E.NOSPC);
      const to = 4 + (1 - table) * LOCK_WORDS;
      next.forEach(({owner, alone, start, end}, i) => this.longs.set([owner, alone ? 1 : 0, start, Math.min(end, Number.MAX_SAFE_INTEGER)].map(BigInt), to + 1 + 4 * i));
      this.longs[to] = BigInt(next.length);
      Atomics.store(this.words, SHARED.table, 1 - table);
      this.gone?.clear();
    } finally {
      Atomics.store(this.words, SHARED.turn, 0);
      Atomics.notify(this.words, SHARED.turn);
    }
  }
  /** Ends the turn of the process `pid`, whose worker was ended, and lets go of its locks. Those of flock(2) are an open file's,
   *  whose number the holder gives, and go as it closes that. */
  ended(pid) {
    Atomics.compareExchange(this.words, SHARED.turn, pid, 0);
    this.gone.add(pid);
    // Where another worker was ended in its turn, the locks go with the next change of them here.
    try { this.locks(HOLDER, list => list); } catch (error) { if (error.errno !== E.AGAIN) throw error; }
  }
}

/** A store ([`PrivateFiles`]) some of whose files are databases that programs in several workers have open at a time: those at
 *  `databases`, the journal beside each and the files that `cosmic.volume` has beside it for the locks of its files are
 *  [`SharedBytes`]. What was written to one goes to the storage as the store commits, unless a program is writing in it then: a
 *  later commit takes it. */
export class SharedFiles {
  constructor(store, {databases, most}) { Object.assign(this, {store, databases, most, named: new Map()}); }
  get low() { return this.store.low; }
  refill() { return this.store.refill(); }
  guards(path) { return this.databases.some(name => path.startsWith(name + '-lock-')); }
  shares(path) { return this.guards(path) || this.databases.some(name => path === name || path === name + '-journal'); }
  share(path, bytes) {
    if (!this.shares(path)) return bytes;
    const shared = SharedBytes.hold(bytes, {most: this.guards(path) ? 2 ** 20 : this.most});
    shared.keep = pid => !this.commit(pid).includes(shared);
    this.named.set(path, shared);
    return shared;
  }
  list() { return this.store.list().map(file => file.kind === 'file' ? {...file, bytes: this.share(file.path, file.bytes)} : file); }
  create(path, kind, mode) {
    const bytes = this.store.create(path, kind, mode);
    return kind === 'file' ? this.share(path, bytes) : bytes;
  }
  held(bytes) { return bytes instanceof SharedBytes ? bytes.bytes : bytes; }
  chmod(bytes, mode) { this.store.chmod(this.held(bytes), mode); }
  /** Has the storage take the database whose journal at `path` goes away, which is what ends a change: whoever has it go has the
   *  database for itself. */
  settle(path) {
    const db = path?.endsWith('-journal') ? this.named.get(path.slice(0, -8)) : undefined;
    if (db) this.gather(() => this.saves([db, this.named.get(path)].filter(one => one)));
  }
  /** Hands what changed in `list` to the store: all of it, or, where the storage has no place for it, nothing. */
  saves(list) {
    for (const one of list) one.bytes.takes(one.size);
    for (const one of list) one.save();
  }
  /** Runs `save`, and commits what it wrote as one. */
  gather(save) {
    this.store.gathers = true;
    try { save(); } finally { this.store.gathers = false; }
    this.store.commit();
  }
  move(bytes, from, to) {
    this.commit();
    this.settle(from);
    this.store.move(this.held(bytes), from, to);
    if (this.named.get(from) === bytes) this.named.delete(from);
    if (bytes instanceof SharedBytes) this.named.set(to, bytes);
  }
  remove(bytes, path) {
    this.settle(path);
    this.store.remove(this.held(bytes), path);
    for (const [name, one] of this.named) if (one === bytes) this.named.delete(name);
  }
  release(bytes) { this.store.release(this.held(bytes)); }
  /** The files that did not go to the storage, as a program other than the process `pid`, which waits, is writing in them. */
  commit(pid = 0) {
    const left = [];
    this.gather(() => {
      for (const [path, db] of this.named) {
        if (path.endsWith('-journal') && this.named.has(path.slice(0, -8))) continue;
        if (this.guards(path)) { this.saves([db]); continue; }
        const both = [db, this.named.get(path + '-journal')].filter(one => one);
        // As a reader of the database does (SQLite's "Database File Locking"): while it reads, no program writes in the file, and
        // the journal at most begins the change to come.
        try {
          db.locks(HOLDER, list => {
            const others = locked(list.filter(lock => lock.owner !== pid), HOLDER, 'r', PENDING, PENDING + 1);
            return [...locked(others, HOLDER, 'r', PENDING + 2, PENDING + 512), ...list.filter(lock => lock.owner === pid)];
          });
        } catch (error) {
          if (error.errno !== E.AGAIN) throw error;
          left.push(...both);
          continue;
        }
        try {
          this.saves(both);
        } finally { db.ended(HOLDER); }
      }
    });
    return left;
  }
  close() { this.commit(); this.store.close(); }
}

export class Host {
  /** `args` with the program's name first, `env`, `files` (path to Uint8Array) in memory or in parts ([`PartedBytes`]), `out(fd, bytes)` for what the
   *  program prints, `schemes` (name to `(url, stream, held, named) => handler`) and the [`Policy`] that holds the program, if
   *  one does. A program that is held reaches a host only by a scheme whose function has `direct` set: it leads to the host and port
   *  that `url` names and, with `held` true, to no other, as by a redirect. Where `named` is false then, only a `*` grants the host, which gives no machine
   *  of a private network: a function that reaches one refuses it. `policies` are those of one that holds it. `away` may have the page run
   *  what this program starts somewhere else, such as in a worker of its own ([`Host.leave`]). With `workers`, true or what makes a worker of the text of its
   *  script, each program runs in one: all go on at once, and one that computes ends by a signal. That needs `SharedArrayBuffer`, which a page has where
   *  its headers keep it apart (`crossOriginIsolated`).
   *
   *  `measure(what)` hears how long programs take: `{kind: 'load', at, ms, args, env}` at the first call of one, `ms` after it was started, which only one
   *  with a worker tells; and `{kind: 'program', at, ms, idle, calls, args, env, code, signal}` at its end. `at` is when it was started, `idle` how
   *  long it waited of `ms`, and `calls` how many calls it made: both are 0 without a worker. One that became another (`exec`) has no `code`. */
  constructor({args = ['cosmic'], env = {}, files = {}, out = () => {}, schemes = {}, policies = [], away = null, workers = false, measure} = {}) {
    Object.assign(this, {args, env, out, away, policies, schemes: {ws: webSocket, wss: webSocket, ...schemes}, shared: new Processes(), pid: 1, group: 1});
    this.shared.measure = measure;
    if (workers) {
      this.shared.worker = typeof workers === 'function' ? workers : worker;
      // Whether the first program's own file was written, whether the host looks for calls, and until when nobody looks (`asked` of `seat`).
      this.shared.flags = new Int32Array(new SharedArrayBuffer(12));
    }
    this.shared.table.set(1, {pid: 1, group: 1, parent: 0, bound: false, host: this, status: null});
    for (const path of ['/', '/dev', '/tmp']) this.nodes.set(path, this.node('dir', null, memoryFiles));
    for (const name of ['null', 'zero']) this.nodes.set('/dev/' + name, Object.assign(this.node('device', null, memoryFiles, 0o666), {name}));
    for (const [path, bytes] of Object.entries(files)) {
      this.parents(path);
      // A database may be a program, which starts only with a mode that lets it.
      const runs = bytes instanceof PartedBytes || decoder.decode(bytes.subarray(0, 16)) === 'SQLite format 3\0';
      this.nodes.set(path, this.node('file', bytes instanceof PartedBytes ? bytes : new MemoryBytes(bytes), memoryFiles, runs ? 0o755 : 0o644));
    }
    /** What the program reads as its input: `stdin.push(bytes)`, then `stdin.end()`. */
    this.stdin = new Stream(this);
    this.descriptors = new Map();
    /** Those that stay open as the program becomes another. */
    this.passed = new Set();
    const root = [this.stdin, {kind: 'device', number: 1}, {kind: 'device', number: 2}, {kind: 'dir', path: '/'}];
    root.forEach((open, fd) => this.hold(fd, open));
    this.root = 3;
  }
  get nodes() { return this.shared.nodes; }
  get mounts() { return this.shared.mounts; }

  /** Names what is open by one more descriptor, `fd`: a child has its parent's, with one place in a file for both. */
  hold(fd, open) {
    open.holders = (open.holders ?? 0) + 1;
    if (open.node) open.node.users++;
    this.descriptors.set(fd, open);
  }
  /** Closes `fd`, and what it names with its last descriptor. With `keeps`, the process's locks of the file stay. */
  release(fd, keeps = false) {
    const open = this.descriptors.get(fd) ?? refuse(E.BADF);
    this.descriptors.delete(fd);
    this.passed.delete(fd);
    if (--open.holders === 0 && open.kind === 'stream') open.close();
    if (!open.node) return;
    // A process lets go of its locks of a file with any descriptor of it, and flock(2)'s goes with the last one.
    this.unlock(open.node, lock => (!keeps && lock.owner === this.pid) || (lock.owner === open.owner && open.holders === 0));
    open.node.users--;
    this.unused(open.node);
  }
  /** Changes the locks of `node`, a list, to what `work` makes of it. */
  locks(node, work) { if (node.bytes instanceof SharedBytes) node.bytes.locks(this.pid, work); else node.locks = work(node.locks ?? []); }
  lock(node, owner, kind, start, end) {
    if (kind === 'w' && node.locks?.some(lock => node.leases?.has(lock.owner) && lock.start < end && lock.end > start)) recall(node);
    this.locks(node, list => locked(list, owner, kind, start, end));
    this.lapse(node);
  }
  unlock(node, gone) {
    if (node.locks?.length || node.bytes instanceof SharedBytes) this.locks(node, list => list.filter(lock => !gone(lock)));
    this.lapse(node);
  }
  /** Lets this program keep its shared lock of the database `fd` while it does not read ([`LEASE`]), and says where. */
  lease(fd) {
    const {node} = this.file(fd), words = this.leases ?? refuse(E.NOSYS);
    if (node.bytes instanceof SharedBytes) refuse(E.NOSYS);
    if (!node.locks?.some(lock => lock.owner === this.pid && !lock.alone)) refuse(E.INVAL);
    const place = node.leases?.get(this.pid)?.[1] ?? words.indexOf(LEASE.free);
    if (place < 0) refuse(E.AGAIN);
    (node.leases ??= new Map()).set(this.pid, [words, place]);
    Atomics.store(words, place, LEASE.idle);
    return place;
  }
  /** Ends the leases of `node` whose program has no lock of it now. */
  lapse(node) {
    for (const [pid, [words, i]] of node.leases ?? []) {
      if (node.locks.some(lock => lock.owner === pid)) continue;
      Atomics.store(words, i, LEASE.free);
      node.leases.delete(pid);
    }
  }

  /** Refuses with `errno` what a policy that holds this program does not allow. */
  obey(allows, errno = E.ACCES) { if (!this.policies.every(allows)) refuse(errno); }
  /** Refuses to make, remove or rename what is at `path`. */
  changes(path, renamed) { this.obey(one => one.changes(path, renamed)); }
  /** Refuses to change the mode or the times of `path`, or of a file open as `open`, which a program that is held opened itself. */
  attributes(path, open) {
    this.obey(one => one.calls.includes('fattr') && (!open || open.by === this), E.PERM);
    this.obey(one => one.gives(path ?? open.path, 'w') || one.gives(path ?? open.path, 'c'));
  }

  node(kind, bytes, store, mode = kind === 'dir' ? 0o755 : 0o644) { return {kind, mode, bytes, store, inode: this.shared.inodes++, time: Date.now(), changed: Date.now(), accessed: BigInt(Date.now()) * 1000000n, users: 0}; }
  parents(path) {
    for (let at = path.indexOf('/', 1); at > 0; at = path.indexOf('/', at + 1)) {
      const parent = path.slice(0, at);
      if (!this.nodes.has(parent)) this.nodes.set(parent, this.node('dir', null, memoryFiles));
    }
  }
  /** Puts the files of `store` ([`PrivateFiles`]) under the directory `path`. */
  mount(path, store) {
    path = '/' + path.split('/').filter(part => part !== '').join('/');
    if (path === '/') throw new Error('private files are mounted under a directory of their own, such as /data');
    this.parents(path + '/');
    this.mounts.push({path, store});
    this.mounts.sort((a, b) => b.path.length - a.path.length);
    const list = store.list();
    for (const {path: within, kind, mode, bytes} of list) this.nodes.set(path + within, this.node(kind, bytes, store, mode));
    // A rename of a directory that was cut off leaves files whose directory has no name yet.
    for (const {path: within} of list) this.parents(path + within);
  }
  /** The store of the files under `path`, and their path in it. */
  store(path) {
    const mount = this.mounts.find(one => path.startsWith(one.path + '/'));
    return mount ? {store: mount.store, within: path.slice(mount.path.length)} : {store: memoryFiles, within: path};
  }

  /** Runs `module` until it ends, and resolves to its exit status. What it started and left ends with it. */
  async run(module) {
    if (!this.shared.began) this.begin(module);
    this.shared.runs = true;
    // An image that `resume` did not take is of no use now, and holds space.
    for (const {store} of this.mounts) store.outdates?.();
    const own = this.nodes.get(this.shared.began.program)?.bytes;
    if (this.shared.worker && own?.constructor === MemoryBytes) {
      // Every program reads it, each in its own worker.
      const bytes = new Uint8Array(new SharedArrayBuffer(own.size));
      bytes.set(own.bytes.subarray(0, own.size));
      own.bytes = bytes;
      // Until it is written: then all read it here.
      for (const name of ['write', 'resize']) own[name] = (...given) => { Atomics.store(this.shared.flags, 0, 1); return MemoryBytes.prototype[name].apply(own, given); };
      this.shared.own = own;
    }
    try {
      for (const {pid, host} of [...this.shared.table.values()]) if (host && pid !== this.pid) host.goes(host.live());
      return (await this.live()).code;
    } finally {
      for (const {host} of [...this.shared.table.values()]) if (host !== this) host?.stop(9);
      // Each closes what it has open before the page may close its files.
      await Promise.all(this.shared.lives);
      for (const spare of this.shared.spares) spare.terminate();
      for (const {store} of this.mounts) {
        try { store.commit?.(); } catch { throw new Error('the last bytes written to private files could not be kept: the storage refused them'); }
      }
    }
  }
  /** What the machine starts with. */
  begin(module) {
    if (this.args[1] === '--database') this.program = this.resolve('/', this.args[2] ?? '');
    for (const one of this.policies) one.program = this.program;
    Object.assign(this.shared, {module, began: {program: this.program, policies: [...this.policies]}});
  }
  /** What an image of this machine fits: this core, this database, and what the page mounts and grants. */
  async fits() {
    const {module, began: {program, policies}} = this.shared, [core] = WebAssembly.Module.customSections(module, 'build_id'), own = this.nodes.get(program)?.bytes;
    const sum = own?.sum ?? (own && String(new Uint8Array(await crypto.subtle.digest('SHA-256', whole(own)))));
    return JSON.stringify([IMAGE, core && String(new Uint8Array(core)), program, sum, this.mounts.map(one => one.path), policies.map(one => one.text)]);
  }
  /** Saves the machine in `store`, one of its [`PrivateFiles`]. What it was goes on in a later page, by [`Host.resume`]: each program from where it waited, with
   *  its memory, what it has open, its pipes, and the files in memory. `note()`, asked once all programs stand still, gives what the page wants to know then, as JSON. What leads out of the page, such as a
   *  connection to a server, is lost, and a read of it says so. A program that comes to no wait in [`Host.SAVE_MS`] after the others is ended by SIGKILL, as all were by the end of the page:
   *  one that computes, or that waits in another coroutine or under a call of C. This needs `workers`, a program by `--database`, and no mount but of `PrivateFiles`.
   *  Returns whether the machine is saved. It has ended then, and also where the storage had no space or its first program came to no wait. A page that is left has time for this while its `pagehide` handler waits. */
  async save(store, note = () => null) {
    const {shared} = this, {table} = shared, stores = [...new Set(this.mounts.map(one => one.store))];
    // A program's own file that was written is not what the next page has.
    if (!shared.worker || !shared.runs || shared.saving || shared.flags[0] || !shared.began.program || !stores.includes(store) || !stores.every(one => one instanceof PrivateFiles)) return false;
    shared.saving = true;
    shared.changed();
    for (let left, before, until; (left = [...table.values()].filter(({host}) => host && !host.image)).length > 0;) {
      if (left.length !== before) { before = left.length; until = performance.now() + Host.SAVE_MS; }
      if (performance.now() > until) for (const {host} of left) host.stop(9);
      await new Promise(done => setTimeout(done, 1));
    }
    try {
      if (table.get(this.pid)?.host !== this) return false;
      for (const one of stores) { try { one.commit(); } catch { return false; } }
      // Each other pool has a mark of the same image, which goes as soon as a file there changes.
      const mark = crypto.getRandomValues(new Uint8Array(16));
      for (const one of stores) if (!await one.keep(one === store ? await this.image_of(note(), mark) : [mark])) return false;
      return true;
    } finally { this.stop(9); }
  }
  /** All that `resume` needs, as a list of bytes: JSON first, then what that names by its place in the list. */
  async image_of(note, mark) {
    const {shared} = this, parts = [null, mark], part = bytes => parts.push(bytes) - 1;
    const policies = new Numbered(one => ({text: one.text, connect: one.connect, program: one.program, given: shared.began.policies.indexOf(one)})), pipes = new Numbered(({chunks, unread, closed}) => ({chunks: chunks.map(part), unread, closed}));
    const nodes = new Numbered(({kind, mode, inode, time, changed, accessed, exact, locks, leases, dropped, name, url, endless, unlisted, numbers, store, bytes}) => ({
      kind, mode, inode, time, changed, accessed: String(accessed), exact: exact === undefined ? exact : String(exact),
      // A lock that is only kept between two reads is not there in the next page: its program takes it again.
      locks: locks?.filter(({owner}) => { const [words, i] = leases?.get(owner) ?? []; return !words || Atomics.load(words, i) !== LEASE.idle; }), dropped, name, url, endless, unlisted, numbers,
      // A file of the storage, or the program's own, is there in the next page.
      bytes: bytes && (dropped || (store === memoryFiles && !(bytes instanceof PartedBytes) && bytes !== shared.own)) ? part(whole(bytes)) : undefined}));
    const opens = new Numbered(open => {
      const {kind, path, flags, at, rights, owner, number, by, node, url, offered, endless} = open;
      const told = {kind, path, flags, at, owner, number, url, offered, endless, by: by?.pid, rights: rights === undefined ? rights : Number(rights), node: node && nodes.of(node)};
      if (kind !== 'stream') return told;
      if (open.exits) return {...told, exits: open.exits.pid};
      if (open instanceof PipeEnd) return {...told, side: open.side, pipe: pipes.of(open.pipe)};
      if (open instanceof Watcher) return {...told, watched: [...open.nodes].map(([id, node]) => [id, nodes.of(node), node.watchers.get(open).whole]), came: [...open.came], last: open.last};
      if (open instanceof Listener) return {...told, port: open.port, most: open.most, held: open.policies.map(one => policies.of(one)), waiting: open.waiting.map(one => opens.of(one))};
      const {far} = open.handler ?? {}, within = open === this.stdin || !open.handler || far instanceof Stream;
      return {...told, stdin: open === this.stdin, chunks: (open.chunks ?? [open.chunk]).map(part), unread: open.unread ?? 0, marks: open.marks ?? 0, open: open.open, far: far instanceof Stream ? opens.of(far) : undefined,
        ended: open.ended ?? true, failed: open.failed || (within || open.ended !== false ? 0 : E.CONNRESET)};
    });
    const table = [...shared.table.values()].map(({pid, group, parent, bound, status, host}) => ({pid, group, parent, bound, status, host: host && {
      program: host.program, args: host.args, env: host.env, root: host.root, passed: [...host.passed], stamp: host.stamp, making: host.making, descriptors: [...host.descriptors].map(([fd, open]) => [fd, opens.of(open)]),
      signals: host.signals ? opens.of(host.signals) : undefined, policies: host.policies.map(one => policies.of(one)), image: {...host.image, bytes: part(host.image.bytes)}}}));
    const paths = [...shared.nodes].map(([path, node]) => [path, nodes.of(node)]);
    const {next, inodes, locked, origin} = shared, now = performance.timeOrigin + performance.now() - origin;
    parts[0] = encoder.encode(JSON.stringify({fits: await this.fits(), note, next, inodes, locked, now, table, paths, nodes: nodes.all, opens: opens.all, pipes: pipes.all, policies: policies.all}));
    return parts;
  }
  /** Takes back the machine that `save` left in `store`, for a host made as that one was, with the same mounts, and before anything is written to them: `run` of `module` then goes on with it.
   *  Returns `{note}`, or null where none is there, where it is of another cosmic, where a pool has changed or the page grants something else, or where `wants(note)` is false: `run` then starts the machine, and the image is gone. */
  async resume(store, module, wants = () => true) {
    if (!this.shared.worker) return null;
    const {shared} = this, stores = new Set(this.mounts.map(one => one.store)), parts = await store.takes(), marks = [];
    for (const one of stores) if (one !== store) marks.push(await one.takes?.());
    if (!parts || !marks.every(one => String(one?.[0]) === String(parts[1]))) return null;
    const {fits, note, next, inodes, locked, now, table, paths, nodes, opens, pipes, policies} = JSON.parse(decoder.decode(parts[0]));
    this.begin(module);
    const same = fits === await this.fits(), there = new Map(this.nodes);
    if (!same || !paths.every(([path, n]) => nodes[n].bytes !== undefined || !['file', 'link'].includes(nodes[n].kind) || there.has(path)) || !wants(note)) { shared.began = null; return null; }
    // The clock of the programs goes on from where it was, as if no time had passed: it is no time of theirs.
    Object.assign(shared, {next, inodes, locked, origin: performance.timeOrigin + performance.now() - now});
    const listed = ({chunks, ...rest}) => ({...rest, chunks: chunks.map(n => parts[n])});
    // The page's own policies stay its own, with what it has granted by them since.
    const held = policies.map(({text, connect, program, given}) => {
      const policy = shared.began.policies[given] ?? new Policy(text);
      policy.connect.push(...connect.filter(one => !policy.connect.includes(one)));
      return Object.assign(policy, {program});
    }), typed = opens.some(one => one.stdin) ? {...this.stdin} : {chunks: []}, pipe = pipes.map(listed);
    const node = nodes.map(({bytes, accessed, exact, locks, kind, mode, ...rest}) => Object.assign(this.node(kind, bytes === undefined ? null : new MemoryBytes(parts[bytes]), memoryFiles, mode), rest,
      {accessed: BigInt(accessed), locks: locks?.map(one => ({...one, end: one.end ?? Infinity}))}, exact === undefined ? {} : {exact: BigInt(exact)}));
    for (const [path, one] of there) if (one.store === memoryFiles) this.nodes.delete(path);
    for (const [path, n] of paths) {
      const mine = there.get(path);
      if (mine && nodes[n].bytes === undefined) { const {store, bytes} = mine; node[n] = Object.assign(mine, node[n], {store, bytes}); }
      this.nodes.set(path, node[n]);
    }
    // First each by itself, then what leads from one to another.
    const processes = new Map(table.map(one => [one.pid, {...one, host: one.host && (one.pid === this.pid ? this : Object.create(Host.prototype))}])), hosts = pid => processes.get(pid)?.host;
    const open = opens.map(one => {
      const {kind, path, flags, at, owner, number, url, offered, endless, rights} = one;
      if (kind !== 'stream') return Object.fromEntries(Object.entries({kind, path, flags, at, owner, number, by: hosts(one.by), rights: rights === undefined ? rights : BigInt(rights), node: node[one.node]}).filter(([, value]) => value !== undefined));
      const made = one.exits !== undefined ? this.exit(processes.get(one.exits) ?? {status: {}}) : one.side ? new PipeEnd(shared, pipe[one.pipe], one.side) : one.waiting ? new Listener(shared, one.port, one.most, one.held.map(n => held[n])) : one.watched ? new Watcher(shared)
        : Object.assign(one.stdin ? this.stdin : new Stream(this), listed({chunks: one.chunks, unread: one.unread, marks: one.marks, open: one.open, ended: one.ended || one.failed > 0, failed: one.failed}), {offered, endless});
      return Object.assign(made, {flags, holders: 0}, url === undefined ? {} : {url});
    });
    opens.forEach(({far, waiting, watched, came, last}, n) => {
      if (far !== undefined) open[n].handler = this.joins(open[far]);
      if (waiting) { open[n].waiting = waiting.map(at => open[at]); shared.ports.set(open[n].port, open[n]); }
      for (const [id, of, whole] of watched ?? []) { open[n].last = id - 1; open[n].watch(node[of], whole); }
      if (watched) Object.assign(open[n], {came: new Set(came), last});
    });
    // What came for the program meanwhile, where it still has its input open.
    for (const bytes of typed.chunks) { if (bytes.length > 0) this.stdin.push(bytes); else this.stdin.mark(); }
    if (typed.ended) this.stdin.end();
    shared.table.clear();
    for (const {pid, host: told} of table) {
      const one = processes.get(pid), {host} = one;
      shared.table.set(pid, one);
      if (!host) continue;
      const {descriptors, passed, signals, policies: by, image, ...rest} = told;
      Object.assign(host, rest, {out: this.out, schemes: this.schemes, shared, pid: one.pid, group: one.group, stopped: null, descriptors: new Map(), passed: new Set(passed), signals: null,
        policies: by.map(n => held[n]), image: {...image, bytes: parts[image.bytes]}});
      if (signals !== undefined) host.guard(open[signals]);
      for (const [fd, n] of descriptors) host.hold(fd, open[n]);
    }
    return {note};
  }
  /** Runs the process to its end, in one program after another where it becomes another (`exec`), and resolves to
   *  `{code, signal}`. */
  async live() {
    let module = this.module ?? this.shared.module, end;
    while (!end) {
      const {args, env, shared: {measure}} = this, one = this.measured = {at: Date.now(), began: performance.now(), idle: 0, calls: 0};
      const told = how => measure?.({kind: 'program', at: one.at, ms: performance.now() - one.began, idle: one.idle, calls: one.calls, args, env, ...how});
      try {
        this.stopped = null;
        end = {code: await this.instance(module), signal: -1};
      } catch (error) {
        // A signal may come between the call and this.
        if (error instanceof Become && this.stopped) end = {code: -1, signal: this.stopped.signal};
        else if (error instanceof Become) module = this.become(error.request);
        else if (error instanceof Exit) end = {code: error.status, signal: error.signal ?? -1};
        else {
          const crashed = {code: -1, signal: 6};
          told(crashed);
          this.over(crashed);
          throw error;
        }
      }
      told(end);
    }
    this.over(end);
    return end;
  }
  /** Has the page run this program by `far({said, over})`, which gives `{input, end, kill}`: `said(fd, bytes)` is what the program prints, and
   *  `over(code, read)` its end, with how much it read. This feeds it what stands behind its descriptor 0, and gives back what it did not read. */
  async leave(far) {
    const {descriptors} = this, input = descriptors.get(0), fed = [], said = [], into = new Uint8Array(65536);
    let end = null, whole = false, unread;
    const wake = () => this.changed();
    const program = far({said: (fd, bytes) => { said.push([fd, bytes]); wake(); }, over: (code, read) => { end = {code, read}; wake(); }});
    const feed = () => {
      while (!whole && (input.kind !== 'stream' || input.side === 'writer' || input.readable())) {
        const got = input.side === 'writer' ? 0 : input.kind === 'stream' ? input.read(into) : input.node?.bytes ? input.node.bytes.read(into, input.at) : 0;
        if (input.node?.bytes) input.at += got;
        if (got > 0) { fed.push(into.slice(0, got)); program.input(fed.at(-1)); } else { whole = true; program.end(); }
      }
    };
    /** Whether what the program printed was taken. One whose reader has gone has a moment to end by
     *  itself, and so to say how much it read, and is then ended by SIGPIPE. */
    const print = ([fd, bytes]) => {
      const open = descriptors.get(fd);
      if (open.kind === 'device') { if (open.number) this.out(open.number, bytes); return true; }
      if (open.kind === 'stream') { try { open.write(bytes); } catch (error) { if (error.errno === E.AGAIN) return false; if (error.errno !== E.PIPE) throw error; unread ??= setTimeout(() => this.stop(13), UNREAD_MS); } return true; }
      if (open.flags & 1) open.at = open.node.bytes.size;
      open.at += open.node.bytes.write(bytes, open.at); touched(open.node);
      return true;
    };
    try {
      while (!this.stopped) {
        while (said.length && print(said[0])) said.shift();
        if (this.stopped || (end && !said.length)) break;
        if (!end) feed();
        await new Promise(done => { this.wake = done; });
      }
      if (this.stopped) program.kill();
      else if (end.read !== undefined) {
        const left = joined(fed).subarray(end.read);
        if (input.node?.bytes) input.at -= left.length; else if (input.kind === 'stream' && left.length) input.back(left);
      }
    } catch (error) {
      program.kill();
      this.over({code: -1, signal: 6});
      throw error;
    } finally { clearTimeout(unread); }
    this.over(this.stopped ? {code: -1, signal: this.stopped.signal} : {code: end.code, signal: -1});
  }
  over({code, signal}) {
    let first;
    for (const fd of [...this.descriptors.keys()]) {
      try { this.release(fd); } catch (error) { first ??= error; }
    }
    // One it kept as it closed the file by another name of it (`chmod`).
    for (const node of this.nodes.values()) this.unlock(node, lock => lock.owner === this.pid);
    this.shared.ended(this.shared.table.get(this.pid), code, signal);
    if (first) throw first;
  }
  /** Runs `module` in a worker, and does what it asks for. */
  async seated(module) {
    const {shared} = this, made = () => shared.worker(`(${seat})()`), held = shared.spares.pop() ?? made(), memory = new SharedArrayBuffer(128 + CALL_MOST + CALL_BESIDE);
    // One is ready for the next program, as a worker takes a while to start: a new one, or one whose program ended by itself.
    if (shared.spares.length === 0) shared.spares.push(made());
    const flags = new Int32Array(memory, 0, 8), words = new BigInt64Array(memory, 32, 12), theirs = new Uint8Array(memory, 128), ours = new Uint8Array(theirs.length);
    const calls = this.calls(), names = Object.keys(SHAPES), list = all => all.map(word => encoder.encode(word + '\0'));
    const one = this.measured, idle = async wait => { const began = performance.now(); const said = await wait; one.idle += performance.now() - began; return said; };
    let asks, again = false;
    this.memory = {buffer: ours.buffer};
    this.leases = new Int32Array(new SharedArrayBuffer(4 * LEASE.most));
    try {
      return await new Promise((done, failed) => {
        this.unseat = failed;
        const answer = errno => {
          theirs.set(ours.subarray(flags[2], flags[3]), flags[2]);
          flags[1] = errno;
          Atomics.store(flags, 0, 0);
          Atomics.notify(flags, 0);
        };
        held.onerror = error => failed(new Error(error.message));
        held.onmessage = ({data}) => {
          if (data.image) { this.image = {...data.image, left: this.left}; return; }
          if (data.exit !== undefined) { again = data.size <= KEPT_MOST; return done(data.exit); }
          if (data.error) return failed(new Error(data.error));
          shared.serve();
        };
        /** Does what the program asks for, and says whether it asked. */
        asks = () => {
          if (this.stopped || Atomics.load(flags, 0) !== 1) return false;
          Atomics.store(flags, 0, 2);
          if (one.calls++ === 0) shared.measure?.({kind: 'load', at: one.at, ms: performance.now() - one.began, args: this.args, env: this.env});
          const name = names[flags[4]], values = [];
          ours.set(theirs.subarray(0, flags[2]));
          const sought = this.descriptors.get(flags[5]);
          if (sought) sought.at = Number(words[11]);
          for (const kind of SHAPES[name]) for (let i = {s: 2, b: 2, r: 2, w: 2, p: 4}[kind] ?? 1; i > 0; i--) values.push(kind === 'N' ? words[values.length] : Number(words[values.length]));
          try {
            const came = name === 'wait' ? idle(this.wait(0)).then(signalled => shared.saving ? SAVES : signalled ? E.INTR : E.OK) : name === 'settle' ? E.OK : calls[name](...values);
            if (name === 'fd_advise') flags[7] = this.leased;
            if (name === 'path_open') flags[6] = came === E.OK && shared.own && !shared.flags[0] && this.descriptors.get(new DataView(ours.buffer).getUint32(values.at(-1), true)).node?.bytes === shared.own ? 1 : 0;
            if (came.then) { shared.owed = true; came.then(answer).catch(failed); } else answer(came);
          } catch (error) { shared.owed = true; failed(error); }
          return true;
        };
        shared.seats.add(asks);
        held.postMessage({module, program: shared.flags[0] ? undefined : shared.own?.bytes, shared: shared.flags, soon: SOON_MS, most: REST_MOST_MS, saves: SAVES, LEASE, leases: this.leases, calls: memory, shapes: SHAPES, origin: shared.origin, image: this.image, args: list(this.args), env: list(Object.entries(this.env).map(([name, value]) => `${name}=${value}`))}, this.image ? [this.image.bytes.buffer] : []);
        this.image = null;
      });
    } finally {
      this.unseat = null;
      shared.seats.delete(asks);
      if (again && shared.spares.length < 2) shared.spares.push(held); else held.terminate();
    }
  }
  async instance(module) {
    if (this.shared.worker) return this.seated(module);
    // One that a page starts by itself, with `calls()`, is paused in no call.
    this.pauses = Host.PAUSES;
    // Those that may wait for what the page answers of an offered file, and a sleep.
    const pausing = name => Host.PAUSES && ['path_open', 'fd_read', 'fd_write', 'path_remove_directory', 'poll_oneoff'].includes(name);
    const calls = new Proxy(this.calls(), {get: (calls, name) => pausing(name) ? new WebAssembly.Suspending(calls[name]) : calls[name]});
    const {exports} = await WebAssembly.instantiate(module, {wasi_snapshot_preview1: calls});
    if (this.stopped) throw this.stopped;
    this.memory = exports.memory;
    const pauses = call => Host.PAUSES ? WebAssembly.promising(call) : call, resume = pauses(exports.cosmic_wasm_resume);
    let status = await pauses(exports.cosmic_wasm_start)();
    while (status === -1) {
      await this.wait(exports.cosmic_wasm_waiting.value);
      if (this.stopped) throw this.stopped;
      status = await resume();
    }
    return status;
  }
  /** Has `signals` get the signals that a guard holds, while it is open. */
  guard(signals) {
    signals.close = () => { if (this.signals === signals) this.signals = null; };
    return this.signals = signals;
  }
  /** Hands `signal` to a guard of the program ([`cosmic.signal`]), or says that none holds it. `stamp` counts them as core/spawn.c does. */
  guards(signal) {
    if (!this.signals || ![1, 2, 15].includes(signal)) return false;
    this.stamp = (Math.floor((this.stamp ?? 0) / STAMP_UNIT) + 1) * STAMP_UNIT + signal;
    this.signals.push(new Uint8Array([signal]));
    this.breaks('once');
    return true;
  }
  /** Ends the program where it waits, by the signal `signal`. */
  stop(signal) {
    this.stopped = Object.assign(new Exit(-1), {signal});
    this.shared.owed = true;
    this.changed();
    this.unseat?.(this.stopped);
  }

  /** What a request of core/wasm/process.c asks to run: `{module, program, args, env, fds}`. */
  request(bytes) {
    const [path, here, cwd, fds, count, ...rest] = decoder.decode(bytes).split('\0'), words = rest.slice(0, count), env = {};
    for (const one of rest.slice(count, -1)) env[one.slice(0, one.indexOf('='))] = one.slice(one.indexOf('=') + 1);
    const at = this.resolve(here, cwd), program = this.resolve(at, path), node = this.found(program), head = new Uint8Array(16);
    if (this.found(at).kind !== 'dir') refuse(E.NOTDIR);
    this.obey(one => one.gives(program, 'rx'));
    // The program that runs may start itself, whatever mode the page gave its file.
    if (node.kind !== 'file' || (program !== this.program && !(node.mode & 0o111))) refuse(E.ACCES);
    node.bytes.read(head, 0);
    env.PWD = at;
    const made = {env, program, fds: fds.split(',').filter(Boolean).map(pair => pair.split('=').map(Number))};
    if (decoder.decode(head) === 'SQLite format 3\0' && this.program) return {...made, args: [words[0], '--database', program, ...words.slice(1)], module: this.shared.module};
    // One that the page alone can run, elsewhere.
    if (this.away) return {...made, args: words, module: null};
    refuse(E.NOEXEC);
  }
  /** The path that `path`, from the directory `from`, names once the links on the way are followed; one at its end is
   *  followed too with `follow`, or where a slash comes after it. */
  resolve(from, path, follow = true) {
    const rest = (path.startsWith('/') ? path : from + '/' + path).split('/').reverse(), parts = [];
    let links = 0;
    while (rest.length > 0) {
      const part = rest.pop();
      if (part === '..') parts.pop(); else if (part !== '' && part !== '.') parts.push(part); else continue;
      if (part.length > NAME_MOST / 3 && encoder.encode(part).length > NAME_MOST) refuse(E.NAMETOOLONG);
      const node = part === '..' ? null : this.nodes.get('/' + parts.join('/'));
      if (node?.kind !== 'link' || (!follow && rest.length === 0)) continue;
      if (++links > LINKS_MOST) refuse(E.LOOP);
      const target = this.target(node);
      rest.push(...target.split('/').reverse());
      if (target.startsWith('/')) parts.length = 0; else parts.pop();
    }
    const whole = '/' + parts.join('/'), numbers = this.nodes.get('/' + parts.slice(0, -1).join('/'))?.numbers, last = parts.at(-1);
    if (numbers && /^[1-9]\d{0,4}$/.test(last) && Number(last) < 65536 && !this.nodes.has(whole)) { this.offer(whole, `${numbers}/${last}`, true); this.nodes.get(whole).unlisted = true; }
    return whole;
  }
  target(node) {
    const bytes = new Uint8Array(node.bytes.size);
    node.bytes.read(bytes, 0);
    return decoder.decode(bytes);
  }
  become({module, program, args, env}) {
    if (!module) refuse(E.NOEXEC);
    const {confined} = this;
    if (confined) confined.program = program;
    Object.assign(this, {program, args, env, confined: null}, confined ? {policies: [...this.policies, confined]} : {});
    // As every descriptor of cosmic's is closed on exec, the standard streams stay, what the process was given, and what `dup2` made.
    for (const fd of [...this.descriptors.keys()]) if (fd > 2 && !this.passed.has(fd)) this.release(fd);
    this.root = Math.max(2, ...this.passed) + 1;
    this.hold(this.root, {kind: 'dir', path: '/'});
    return module;
  }
  /** What `away` runs a program by, where the page runs it elsewhere. `given` has the descriptor of this process for each of the program's, where they differ. */
  elsewhere({module, program, args, env}, policies, given) {
    const terminal = [0, 1, 2].map(fd => { const open = this.descriptors.get(given ? given.get(fd) : fd); return open === this.stdin || !!open?.number; });
    return this.away?.({program, args: module ? [args[0], ...args.slice(3)] : args, env, policies: policies.map(one => one.text), terminal});
  }
  /** Starts what `request` says as a child, held to `policy` too where one is given, and returns its number. */
  spawn({module, program, args, env, fds}, grouped, bound, policy) {
    this.obey(one => one.calls.includes('fork'), E.PERM);
    if (policy) policy.program = program;
    const pid = this.shared.next++, host = Object.create(Host.prototype), group = grouped ? pid : this.group;
    Object.assign(host, {module, program, args, env, out: this.out, schemes: this.schemes, shared: this.shared, pid, group, descriptors: new Map(), passed: new Set(fds.map(([fd]) => fd).filter(fd => fd > 2)),
      policies: policy ? [...this.policies, policy] : this.policies});
    const given = new Map([[0, 0], [1, 1], [2, 2], ...fds]);
    for (const [fd, ours] of given) if (!this.descriptors.has(ours)) refuse(E.BADF);
    const far = this.elsewhere({module, program, args, env}, host.policies, given);
    if (!far && !module) refuse(E.NOEXEC);
    for (const [fd, ours] of given) host.hold(fd, this.descriptors.get(ours));
    host.root = Math.max(2, ...given.keys()) + 1;
    host.hold(host.root, {kind: 'dir', path: '/'});
    this.shared.table.set(pid, {pid, group, parent: this.pid, bound, host, status: null});
    host.goes(far ? host.leave(far) : host.live());
    return pid;
  }
  /** Notes `life`, of a program that goes on beside the one that started it. */
  goes(life) {
    const {lives} = this.shared, one = life.catch(error => this.out(2, encoder.encode(`${this.args[0]}: ${error.stack ?? error}\n`))).finally(() => lives.delete(one));
    lives.add(one);
  }

  /** What is ready to be read once the process `one` has ended. */
  exit(one) { return {kind: 'stream', holders: 0, exits: one, chunk: new Uint8Array(), readable: () => one.status !== null, writable: () => false, close() {}, read: () => 0, write: () => refuse(E.BADF)}; }
  /** Whether this program may signal another, and so know of it. One that is held signals what is held as it is: itself, and what it started. */
  signals_to({parent, host}) { return this.policies.every(one => host ? host.policies.includes(one) : parent === this.pid); }
  /** The files of /dev/process/, by which core/wasm/process.c asks for processes: what is asked is done as the file is
   *  opened, or, where a program is handed over, as the answer is read. */
  process(what) {
    const [name, ...words] = what.split(':'), number = at => Number(words[at]), {shared} = this;
    const says = text => ({kind: 'stream', holders: 0, chunk: typeof text === 'string' ? encoder.encode(text) : text, readable: () => true, writable: () => true, close() {},
      read(into) { const part = this.chunk.subarray(0, into.length); into.set(part); this.chunk = this.chunk.subarray(part.length); return part.length; }, write: () => refuse(E.BADF)});
    const takes = act => {
      const parts = [], file = says('');
      let asked = false;
      return Object.assign(file, {
        write(bytes) { parts.push(bytes); return bytes.length; },
        read(into) {
          if (!asked) { asked = true; file.chunk = encoder.encode(act(joined(parts))); }
          const part = file.chunk.subarray(0, into.length);
          into.set(part);
          file.chunk = file.chunk.subarray(part.length);
          return part.length;
        },
      });
    };
    switch (name) {
      case 'self': return says(String(this.pid));
      case 'making': this.making = number(0) & 0o7777; return says('');
      case 'chmod': {
        const open = this.descriptors.get(number(0)) ?? refuse(E.BADF), node = open.node ?? this.nodes.get(open.path);
        if (node) this.attributes(undefined, open);
        // One opened for this alone is closed here: a chmod(2) lets go of no lock, as a close does.
        if (words[2] === 'close') this.release(number(0), true);
        if (!node) return says('');
        node.mode = number(1) & 0o7777; node.changed = Date.now(); node.names?.tell(node);
        if (node.bytes) node.store.chmod?.(node.bytes, node.mode);
        return says('');
      }
      case 'dup': return this.descriptors.get(number(0)) ?? refuse(E.BADF);
      case 'parent': return says(String(shared.table.get(this.pid).parent));
      case 'program': return says(this.program ? this.program + '\0' : '');
      case 'core': {
        // The linker's name of the module, after its length: a section it leaves in what is written on the core too.
        const [section] = WebAssembly.Module.customSections(this.shared.module, 'build_id');
        return says(section ? new Uint8Array(section).subarray(1) : '');
      }
      case 'children': return says(shared.of(this.pid, -1).map(one => one.pid).join(' '));
      case 'spawn': return takes(bytes => String(this.spawn(this.request(bytes), number(0) === 1, number(1) === 1)));
      // As `spawn`, with the policy's text first: a name of its own, so that a host that holds nothing starts nothing.
      case 'hold': return takes(bytes => {
        const end = bytes.indexOf(0), policy = policy_in(bytes.subarray(0, end));
        return String(this.spawn(this.request(bytes.subarray(end + 1)), number(0) === 1, number(1) === 1, policy));
      });
      // Has the program that this one becomes next (`exec`) held to a policy too, or to none more by no text.
      case 'confine': return takes(bytes => { this.confined = bytes.length > 0 ? policy_in(bytes) : null; return ''; });
      case 'exec': return takes(bytes => {
        const request = this.request(bytes);
        // The program that asks goes on. It may start one that runs elsewhere as a child, and act on a signal that its guard holds.
        if (!request.module || this.elsewhere(request, this.policies)) refuse(E.NOEXEC);
        if (this.signals?.unread) refuse(E.INTR);
        throw new Become(request);
      });
      case 'status': {
        const mine = shared.of(this.pid, number(0));
        if (mine.length === 0) refuse(E.CHILD);
        const one = mine.find(({status}) => status);
        if (one) shared.table.delete(one.pid);
        return says(one ? `${one.pid} ${one.status.code} ${one.status.signal}` : '0 -1 -1');
      }
      case 'exit': {
        const one = shared.of(this.pid, number(0))[0] ?? refuse(E.SRCH);
        return this.exit(one);
      }
      // Those that this program may signal, by number, and what one is: its parent, its group, whether it has ended, and its words
      // and its environment, a list each.
      case 'list': return says([...shared.table.values()].filter(one => this.signals_to(one)).map(one => one.pid).join(' '));
      case 'about': {
        const one = shared.table.get(number(0));
        if (!one || !this.signals_to(one)) refuse(E.SRCH);
        const {args = [], env = {}} = (one.status === null && one.host) || {}, list = Object.entries(env).map(entry => entry.join('='));
        return says([one.parent, one.group, Number(one.status !== null), args.length, ...args, ...list].map(word => word + '\0').join(''));
      }
      case 'kill': {
        const pid = number(0), signal = number(1), named = [...shared.table.values()].filter(one => pid > 0 ? one.pid === pid : one.group === -pid);
        if (!(Number.isInteger(signal) && signal >= 0 && signal <= 64)) refuse(E.INVAL);
        if (named.length === 0) refuse(E.SRCH);
        const all = named.filter(one => this.signals_to(one));
        if (all.length === 0) refuse(E.PERM);
        // Those a program ignores unless it asks for them: SIGCHLD, SIGCONT, SIGURG and SIGWINCH.
        if (signal !== 0 && ![17, 18, 23, 28].includes(signal)) for (const {host} of all) {
          if (host?.guards(signal)) continue;
          if (host === this) throw Object.assign(new Exit(-1), {signal});
          host?.stop(signal);
        }
        return says('');
      }
      case 'watch': return new Watcher(shared);
      case 'watch-add': {
        const watcher = this.descriptors.get(number(0)), whole = number(1) === 1;
        if (!(watcher instanceof Watcher)) refuse(E.INVAL);
        return takes(bytes => {
          const path = this.resolve('/', decoder.decode(bytes), false), node = this.found(path);
          // As a program that is held may learn that a file is there, it may learn that it went.
          if (whole) this.obey(one => one.gives(path, 'r'));
          return String(watcher.watch(node, whole));
        });
      }
      case 'watch-remove': {
        const watcher = this.descriptors.get(number(0));
        if (!(watcher instanceof Watcher)) refuse(E.INVAL);
        watcher.unwatch(number(1));
        return says('');
      }
      // The signals that a guard of the program holds, while this is open: a byte wakes who waits, and `stamp` says what came.
      case 'signals': return this.guard(Object.assign(new Stream(this), {open: true}));
      case 'stamp': return says(String(this.stamp ?? 0));
      case 'pipe': {
        if (words[0] === 'writer') {
          const pipe = this.pipe ?? refuse(E.INVAL);
          this.pipe = null;
          return new PipeEnd(shared, pipe, 'writer');
        }
        // Its other end is asked for next, by this program: others make theirs meanwhile.
        this.pipe = {chunks: [], unread: 0, closed: {reader: false, writer: false}};
        return new PipeEnd(shared, this.pipe, 'reader');
      }
      case 'lock': case 'flock': {
        const open = this.descriptors.get(number(0)) ?? refuse(E.BADF), start = number(2), length = number(3);
        const node = open.node ?? this.nodes.get(open.path);
        // As fcntl(2) has it, a lock alone needs a file open to be written.
        if (name === 'lock' && words[1] === 'w' && open.kind === 'file' && !(open.rights & WRITES)) refuse(E.BADF);
        // A file opened to be neither read nor written is no way to hold a lock of it.
        this.obey(one => open.kind === 'dir' ? one.gives(open.path, 'r') : open.kind !== 'file' || open.rights & (READS | WRITES));
        if (node) this.lock(node, name === 'lock' ? this.pid : open.owner ??= -++this.shared.locked, words[1], start, length === 0 ? Infinity : start + length);
        return says('');
      }
      default: return refuse(E.NOENT);
    }
  }

  /** The program's memory, whose bytes move when it grows. */
  get view() {
    if (this.held?.buffer !== this.memory.buffer) this.held = new DataView(this.memory.buffer);
    return this.held;
  }
  bytes(at, length) { return new Uint8Array(this.memory.buffer, at, length); }

  /** Whether what the program waits for has come. */
  ready(list) {
    return list.some(([fd, events]) => {
      const open = this.descriptors.get(fd);
      return open?.kind !== 'stream' || ((events & POLL_IN) && open.readable()) || ((events & POLL_OUT) && open.writable()) || open.failed;
    });
  }
  /** Waits for what the record at `record` says, or until `moved()`, for a page that resumes the program by itself too. */
  async wait(record, moved) {
    const view = this.view, fds = view.getUint32(record, true), count = view.getUint32(record + 4, true);
    const timeout = view.getBigInt64(record + 8, true), list = [];
    for (let i = 0; i < count; i++) list.push([view.getInt32(fds + 8 * i, true), view.getInt16(fds + 8 * i + 4, true)]);
    return this.waits(list, timeout < 0n ? Infinity : performance.now() + Number(timeout) / 1e6, fds !== 0, moved);
  }
  /** Waits until one of `list` is ready, each a descriptor and what is asked of it, or until the time `until`. `hears` says that a signal which a guard
   *  of the program holds ends the wait too, as it does poll(2)'s, and no sleep, which has no descriptors. Returns whether one did. */
  async waits(list, until, hears, moved = () => false) {
    this.broken = false;
    const came = this.stamp, woken = () => hears && this.stamp !== came;
    // What cannot be written or made now is refused where the program next asks for it.
    for (const {store} of this.mounts) {
      try { store.commit?.(); if (store.low) await store.refill(); } catch { /* as said */ }
    }
    await turn();
    for (;;) {
      let left = until - performance.now();
      this.left = woken() ? 0 : left === Infinity ? null : Math.max(0, left);
      if (this.stopped || this.shared.saving || moved() || this.ready(list)) return false;
      if (woken()) return true;
      if (left <= 0) return false;
      // Nothing tells of a socket that has sent its bytes, so that is asked for.
      if (list.some(([fd, events]) => (events & POLL_OUT) && this.descriptors.get(fd)?.open)) left = Math.min(left, 10);
      await new Promise(resolve => {
        // One that never ends has none: a timer keeps the program of a Worker in memory, and paid for (worker.mjs).
        const timer = left === Infinity ? undefined : setTimeout(resolve, Math.min(left, 0x7fffffff));
        this.wake = () => { clearTimeout(timer); resolve(); };
      });
      this.wake = null;
      // A browser makes a timer set in the task of a timer, after a few of those, wait 4 ms at the least.
      if (left < 5) await turn();
    }
  }
  changed() { if (this.wake) { this.shared.owed = true; this.wake(); } }
  /** Whether the browser can pause a program inside a call of the host's (JSPI). */
  static PAUSES = 'Suspending' in WebAssembly && 'promising' in WebAssembly;
  /** How long after the last program was saved another may compute before it waits, or is ended ([`Host.save`]). On a busy computer a program gets
   *  little of the processor, and one that would wait soon can need more than a second. */
  static SAVE_MS = 2000;
  /** Resolves once `ready()`, for one call that the program is paused in, whatever coroutine or C it is under. All of the
   *  program stands still meanwhile, its tasks too, until `breaks` has the call fail. */
  async paused(ready) {
    this.pausing = true;
    while (!this.stopped && !this.broken && !ready()) await new Promise(resolve => { this.wake = resolve; });
    this.wake = null; this.pausing = false;
    if (this.stopped) throw this.stopped;
    if (this.broken === 'once') { this.broken = false; refuse(E.CANCELED); }
    if (this.broken) refuse(E.CANCELED);
  }
  /** Resolves once `left()`, in milliseconds, is 0, for a sleep in C that the program is paused in: the others run meanwhile, as one of them may
   *  hold the lock that this one sleeps for. Only the program's end cuts it short: a wait for a lock is many short sleeps,
   *  and C looks for a signal after each. */
  async sleeps(left) {
    for (let ms; !this.stopped && (ms = left()) > 0;) {
      await new Promise(resolve => {
        const timer = setTimeout(resolve, Math.min(ms, 0x7fffffff));
        this.wake = () => { clearTimeout(timer); resolve(); };
      });
    }
    this.wake = null;
    if (this.stopped) throw this.stopped;
  }
  /** Has the call that the program is paused in fail, as for a Ctrl-C, which the program itself cannot hear then, and those
   *  that it makes before it waits in `Poll` again, where it hears it: with `how` 'once' that call alone. */
  breaks(how = true) { if (!this.pausing) return; this.broken = how; this.wake?.(); }
  /** Puts a file at `path` that the page answers, where the browser can pause a program: each opening of it opens the stream
   *  `url`, with `?r`, `?w` or `?rw` for what it is opened for. A read waits for bytes, and a write until `unsent()` of the
   *  handler is 0, of which the page tells by `shared.changed()`. One that `lingers`, whose bytes may be long in coming, is told
   *  to be a named pipe: who opens it with O_NONBLOCK, as the shell does with those, waits in `Poll` while its tasks go on. One that is
   *  `endless` never blocks, however it is opened, as whoever reads it may have other tasks. */
  offer(path, url, lingers = false, endless = false) {
    this.parents(path);
    this.nodes.set(path, Object.assign(this.node('device', null, memoryFiles, 0o666 | (lingers ? PIPE : 0)), {url, endless}));
  }
  /** Puts a directory at `path` that has a file for each number from 1 to 65535, as `offer` puts one, of the stream `url/NUMBER`. It does not list
   *  them, as each opening of one may do something. */
  offer_numbers(path, url) { this.parents(path + '/'); this.nodes.get(path).numbers = url; }
  /** Puts a Unix socket at `path`: each connection to it, and each opening of it as a file, opens the stream `url`, a file's with a query as `offer`
   *  has it. A link to it is as good. */
  offer_socket(path, url) { this.parents(path); this.nodes.set(path, this.socket(url)); }
  socket(url) { return Object.assign(this.node('stream', null, memoryFiles, 0o666), {url}); }
  /** Lets a program remove the directory `path` of offered files, once it is empty: the page is asked by the stream `url?x`, and
   *  answers when what it stands for is gone. */
  offer_removal(path, url) { this.nodes.get(path).url = url; }
  async removed(path, node) {
    const stream = Object.assign(this.openUrl(`${node.url}?x`), {url: path, offered: true, flags: 0});
    try {
      await this.paused(() => stream.open || stream.ended);
      if (stream.failed) refuse(E.ACCES);
    } finally { stream.close(); }
    if (this.nodes.get(path) === node) this.drop(path, node);
  }
  async answered(path, url, flags, at) {
    const stream = Object.assign(this.openUrl(url), {url: path, offered: true, flags, endless: this.nodes.get(path)?.endless});
    try {
      await this.paused(() => stream.open || stream.ended);
      if (stream.failed) refuse(E.ACCES);
    } catch (error) { stream.close(); throw error; }
    this.view.setUint32(at, this.descriptor(stream), true);
  }

  text(at, length) {
    try { return strict.decode(this.bytes(at, length).slice()); } catch { return refuse(E.ILSEQ); }
  }
  /** Refuses a directory held open that was removed, whatever has its name now. */
  standing(open) { if (open.node && this.nodes.get(open.path) !== open.node) refuse(E.NOENT); }
  path(fd, at, length, follow = false) {
    const from = this.descriptors.get(fd) ?? refuse(E.BADF);
    if (from.kind !== 'dir') refuse(E.NOTDIR);
    this.standing(from);
    // As WASI has it, a path is under its directory whether a slash begins it or not.
    return this.resolve(from.path, './' + this.text(at, length), follow);
  }
  /** The path of a name that is to be taken away or put in place, a link itself rather than what it leads to: with a slash
   *  after it, it is a directory's. */
  named(fd, at, length) {
    const text = this.text(at, length), bare = text.replace(/\/+$/, ''), from = this.descriptors.get(fd) ?? refuse(E.BADF);
    this.standing(from);
    if (bare === text || bare === '') return this.path(fd, at, length);
    const path = this.resolve(from.path, './' + bare, false), node = this.nodes.get(path);
    if (node && node.kind !== 'dir') refuse(E.NOTDIR);
    return path;
  }
  found(path) { return this.nodes.get(path) ?? refuse(E.NOENT); }
  /** Refuses a path whose directory is not there. */
  place(path) {
    const parent = this.nodes.get(path.slice(0, path.lastIndexOf('/')) || '/') ?? refuse(E.NOENT);
    if (parent.kind !== 'dir') refuse(E.NOTDIR);
  }
  children(path) { return [...this.nodes.within(path)].filter(([, node]) => !node.unlisted); }
  make(path, kind) {
    this.place(path);
    const {store, within} = this.store(path);
    const node = this.node(kind, store.create(within, kind, this.making), store, this.making);
    this.making = undefined;
    this.nodes.set(path, node);
    return node;
  }
  drop(path, node) {
    node.store.remove(node.bytes, this.store(path).within);
    this.nodes.delete(path);
    node.dropped = true;
    this.unused(node);
  }
  unused(node) { if (node.dropped && node.users === 0 && node.bytes) node.store.release?.(node.bytes); }

  /** Listens at the port that `words`, `<host>:<port>:<most>`, names, 0 for a free one. */
  listen(words) {
    const [, host, asked, most] = /^(.*):(\d+):(\d+)$/.exec(words) ?? refuse(E.INVAL), {ports} = this.shared;
    if (!/^[\d.]+$|^\[[\da-f:.]+\]$/i.test(host)) refuse(E.INVAL);
    if (!LOOPBACK.test(host) && host !== '0.0.0.0' && host !== '[::]') refuse(E.ADDRNOTAVAIL);
    let port = Number(asked);
    if (port === 0) for (port = 49152; ports.has(port); ) port++;
    if (ports.has(port)) refuse(E.ADDRINUSE);
    const listener = new Listener(this.shared, port, Number(most), this.policies);
    ports.set(port, listener);
    return listener;
  }
  /** Connects the page to the program that listens at `port`. What the program writes comes to `far`, `{push(bytes), end(),
   *  unread?}`, and what comes back is `{write(bytes), close(), unsent()}`. Throws where none listens. */
  connect(port, far) {
    const listener = this.shared.ports.get(port);
    if (!listener || listener.waiting.length >= listener.most) refuse(E.CONNREFUSED);
    const near = new Stream(this);
    near.handler = this.joins(far);
    near.url = `127.0.0.1:${port}`;
    near.opened();
    listener.waiting.push(near);
    this.shared.changed();
    return this.joins(near);
  }
  /** The handler of one end of a connection within the page, whose other end is `far`. */
  joins(far) { return {far, write: bytes => far.push(bytes), close: () => far.end(), unsent: () => far.unread ?? 0, taken: () => this.shared.changed()}; }
  /** The address of the socket at `path`, which a file of a program names a port by (internal/cosmic/page_stream.tl), and the path once links are followed. */
  socket_at(path) {
    const real = this.resolve('/', path), node = this.nodes.get(real);
    if (node?.kind === 'stream') return {real, url: node.url};
    const text = node?.kind === 'file' && node.bytes.size <= 64 ? this.target(node) : '', [, port] = /^listens at port (\d+)\n$/.exec(text) ?? [];
    return {real, url: port && `tcp:127.0.0.1:${port}`, port: Number(port), file: true};
  }
  /** What a program that is held opens by `given`: `{url, sent, near, named}`, where `near` is a server that was mounted or listens under the same policy, which is given `sent` first.
   *  Each policy must give it. */
  leads(given) {
    const scheme = given.slice(0, given.indexOf(':')), roots = this.policies.filter(one => one.mounts), others = this.policies.filter(one => !one.mounts);
    if (['listen', 'accept', 'hidden'].includes(scheme)) {
      if (others.length > 0) refuse(E.ACCES);
      const listener = scheme === 'accept' && this.shared.ports.get(Number(given.slice(7)));
      if (listener) this.obey(one => listener.policies.includes(one));
      return {url: given, near: true, named: false};
    }
    const to = ['tcp', 'tls', 'ws', 'wss'].includes(scheme) ? reached(scheme, given) : null, socket = scheme === 'unix' && others.length === 0 ? this.socket_at(given.slice(5)) : null;
    const port = socket ? socket.port : to && scheme === 'tcp' && LOOPBACK.test(to.host) ? to.port : 0, listener = this.shared.ports.get(port), limits = [];
    for (const one of roots) {
      if (listener?.policies.includes(one)) continue;
      // A file that the program can change could name the port of any other.
      if (socket?.file && (one.gives(socket.real, 'w') || one.gives(socket.real, 'c'))) refuse(E.ACCES);
      const parts = socket || to ? one.parts(socket ? `unix:${socket.real}` : given) : [];
      if (parts.length === 0) refuse(E.ACCES);
      if (!parts.includes('/')) limits.push(limit(parts));
    }
    if (socket && !socket.url) refuse(socket.file && this.nodes.has(socket.real) ? E.CONNREFUSED : E.NOENT);
    if (!others.every(one => to && one.reaches(to.host, to.port))) refuse(E.ACCES);
    return {url: socket ? socket.url : to.sent, sent: limits.length > 0 ? joined(limits) : null, near: others.length === 0, named: others.every(one => one.reaches(to.host, to.port, true))};
  }
  openUrl(given) {
    const held = this.policies.length > 0, socket = !held && given.startsWith('unix:') ? this.nodes.get(this.resolve('/', given.slice(5))) : null;
    const {url, sent = null, near, named} = held ? this.leads(given) : {url: socket?.kind === 'stream' ? socket.url : given, near: true, named: true};
    const stream = Object.assign(new Stream(this), {first: sent}), scheme = url.slice(0, url.indexOf(':')), rest = url.slice(scheme.length + 1);
    if (scheme === 'listen') return this.listen(rest);
    if (scheme === 'accept') return this.shared.ports.get(Number(rest))?.waiting.shift() ?? refuse(E.AGAIN);
    const [, host, port] = (scheme === 'tcp' && /^(.*):(\d+)$/.exec(rest)) || [];
    if (host && LOOPBACK.test(host) && this.shared.ports.has(Number(port))) {
      stream.url = url;
      stream.handler = this.connect(Number(port), stream);
      stream.opened();
      return stream;
    }
    // The port of a socket file, which no system has.
    if (host && Number(port) > 65535) refuse(E.CONNREFUSED);
    if (host && LOOPBACK.test(host) && !Object.hasOwn(this.schemes, 'tcp')) refuse(E.CONNREFUSED);
    const handler = Object.hasOwn(this.schemes, scheme) ? this.schemes[scheme] : refuse(E.NOENT);
    if (!near && !handler.direct) refuse(E.ACCES);
    // What it is named by where it fails: a query, a WebSocket's subprotocols after a `#`, and what a program is started
    // with after a `{` may hold a token.
    stream.url = (given.startsWith('unix:') ? given : url).split(/[?#{]/, 1)[0];
    try { stream.handler = handler(url, stream, !near, named); stream.begins(); } catch (error) { stream.fail(error.message); }
    return stream;
  }
  descriptor(open) {
    let fd = 0;
    while (this.descriptors.has(fd)) fd++;
    this.hold(fd, open);
    return fd;
  }
  /** The open file `fd`, which was opened for what `right` asks. */
  file(fd, right = 0n, without = E.BADF) {
    const open = this.descriptors.get(fd) ?? refuse(E.BADF);
    if (open.kind !== 'file') refuse(open.kind === 'dir' ? E.ISDIR : E.SPIPE);
    return ((open.rights ?? right) & right) === right ? open : refuse(without);
  }
  /** Calls `each` with the parts of an iovec list until one is not filled whole, and gives the total. */
  parts(list, count, each) {
    let total = 0;
    for (let i = 0; i < count; i++) {
      const view = this.view, part = this.bytes(view.getUint32(list + 8 * i, true), view.getUint32(list + 8 * i + 4, true));
      if (part.length === 0) continue;
      let done;
      try { done = each(part, total); } catch (error) { if (total > 0) break; throw error; }
      total += done;
      if (done < part.length) break;
    }
    return total;
  }
  stat(at, kind, node) {
    this.bytes(at, 64).fill(0);
    const view = this.view, kept = BigInt(Math.round(node?.time ?? 0)), changed = BigInt(node?.changed ?? 0) * 1000000n;
    // A time that was set is told to the nanosecond, until another takes its place.
    const time = node?.exact !== undefined && node.exact / 1000000n === kept ? node.exact : kept * 1000000n;
    view.setBigUint64(at, 1n, true);
    view.setBigUint64(at + 8, BigInt(node?.inode ?? 0), true);
    view.setUint8(at + 16, KIND[kind]);
    // The mode goes where one link needs no room (core/wasm/compat.h).
    view.setBigUint64(at + 24, 1n | BigInt((node?.mode ?? 0o600) + 1) << 32n, true);
    view.setBigUint64(at + 32, BigInt(kind === 'file' || kind === 'link' ? node.bytes.size : 0), true);
    view.setBigUint64(at + 40, node?.accessed ?? time, true);
    view.setBigUint64(at + 48, time, true); view.setBigUint64(at + 56, changed, true);
  }

  calls() {
    const u32 = (at, value) => this.view.setUint32(at, value, true), u64 = (at, value) => this.view.setBigUint64(at, BigInt(value), true);
    const words = list => list.map(word => encoder.encode(word + '\0'));
    const args = words(this.args), env = words(Object.entries(this.env).map(([name, value]) => `${name}=${value}`));
    const sizes = list => (count, size) => { u32(count, list.length); u32(size, list.reduce((sum, one) => sum + one.length, 0)); };
    const copy = list => (at, to) => { for (const one of list) { u32(at, to); this.bytes(to, one.length).set(one); at += 4; to += one.length; } };
    // The page's finer clock may stand still while the machine sleeps, so it is held to the date.
    let origin = performance.timeOrigin;
    const now = clock => {
      const at = performance.now();
      if (clock === 0 && Math.abs(origin + at - Date.now()) > 20) origin = Date.now() - at;
      return clock === 0 ? BigInt(Math.floor(origin)) * 1000000n + BigInt(Math.round((origin % 1 + at) * 1e6)) : BigInt(Math.round(at * 1e6));
    };
    const time = (node, accessed, at, flags) => {
      // Reading a file moves no time of it: that of access is when it was made, or what a program set.
      if (flags & 3) node.accessed = flags & 2 ? now(0) : accessed;
      flags >>= 2;
      node.changed = Date.now();
      if (flags & 2) node.time = node.changed; else if (flags & 1) { node.time = Number(at / 1000000n); node.exact = at; }
      node.names?.tell(node);
    };
    const table = {
      args_sizes_get: sizes(args), args_get: copy(args), environ_sizes_get: sizes(env), environ_get: copy(env),
      clock_res_get: (clock, at) => u64(at, 1000), clock_time_get: (clock, precision, at) => u64(at, now(clock)),
      random_get: (at, length) => { for (let i = 0; i < length; i += 65536) crypto.getRandomValues(this.bytes(at + i, Math.min(65536, length - i))); },
      proc_exit: status => { throw new Exit(status); }, sched_yield: () => {},
      fd_close: fd => {
        this.release(fd);
      },
      fd_renumber: (from, to) => {
        const open = this.descriptors.get(from) ?? refuse(E.BADF);
        if (from === to) return void this.passed.add(to);
        if (to < 0 || to > DESCRIPTOR_MOST) refuse(E.BADF);
        if (to === this.root) refuse(E.BUSY);
        if (this.descriptors.has(to)) table.fd_close(to);
        this.descriptors.delete(from);
        this.descriptors.set(to, open);
        this.passed.add(to);
      },
      fd_fdstat_get: (fd, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        this.bytes(at, 24).fill(0);
        this.view.setUint8(at, KIND[open.kind]);
        this.view.setUint16(at + 2, open.kind === 'stream' && !open.offered && !open.side ? NONBLOCK : open.flags ?? 0, true);
        // No seek or tell of a device, which is how wasi-libc knows a terminal.
        u64(at + 8, open.kind === 'device' && open.number ? 0x1fffffdb : 0x1fffffff);
        u64(at + 16, 0x1fffffff);
        if (open.rights !== undefined) u64(at + 8, open.rights & 0x1fffffffn);
      },
      fd_fdstat_set_flags: (fd, flags) => { (this.descriptors.get(fd) ?? refuse(E.BADF)).flags = flags; },
      fd_sync: fd => { (this.descriptors.get(fd) ?? refuse(E.BADF)).node?.bytes?.flush(this.pid); }, fd_datasync: fd => table.fd_sync(fd),
      fd_advise: (fd, at, length, advice) => { if (advice === LEASE.give) this.leased = this.lease(fd); }, fd_allocate: (fd, at, length) => {
        const {node} = this.file(fd, ALLOCATES), size = place(at) + place(length);
        if (size > node.bytes.size) { node.bytes.resize(size); touched(node); }
      },
      fd_filestat_get: (fd, at) => { const open = this.descriptors.get(fd) ?? refuse(E.BADF); this.stat(at, open.offered ? 'device' : open.kind, open.node ?? this.nodes.get(open.offered ? open.url : open.path)); },
      fd_filestat_set_size: (fd, size) => { const {node} = this.file(fd, SIZES, E.INVAL); node.bytes.resize(place(size)); touched(node); },
      fd_filestat_set_times: (fd, access, modified, flags) => { const open = this.file(fd); this.attributes(undefined, open); time(open.node, access, modified, flags); },
      path_filestat_set_times: (fd, follow, at, length, access, modified, flags) => { const path = this.path(fd, at, length, follow & 1), node = this.found(path); this.attributes(path); time(node, access, modified, flags); },
      // wasi-libc asks from 3 on until one is not open: those a child is handed come before the root, and are none.
      fd_prestat_get: (fd, at) => { if (fd > this.root) refuse(E.BADF); u32(at, fd === this.root ? 0 : 1); u32(at + 4, 1); },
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
        if (open.kind === 'device') return u32(at, open.node?.name === 'zero' ? this.parts(list, count, part => part.fill(0).length) : 0);
        const read = () => u32(at, this.parts(list, count, (part, done) => open.read(part, done)));
        if (open.offered && !open.endless && !(open.flags & NONBLOCK) && !open.readable()) return this.paused(() => open.readable()).then(read);
        if (open.kind === 'stream') return read();
        const {node} = this.file(fd, READS), total = this.parts(list, count, (part, done) => node.bytes.read(part, open.at + done));
        open.at += total;
        u32(at, total);
      },
      fd_pread: (fd, list, count, from, at) => {
        const {node} = this.file(fd, READS);
        u32(at, this.parts(list, count, (part, done) => node.bytes.read(part, place(from) + done)));
      },
      fd_write: (fd, list, count, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        if (open.kind === 'device') return u32(at, this.parts(list, count, part => { if (open.number) this.out(open.number, part.slice()); return part.length; }));
        const write = () => u32(at, this.parts(list, count, part => open.write(part.slice()))); // a copy, which a handler may keep
        if (open.side === 'writer' && !open.writable()) {
          if (open.flags & NONBLOCK) refuse(E.AGAIN);
          if (this.shared.worker || this.pauses) {
            // As the machine is saved its reader may stand still, so the pipe takes more: the program then comes to a wait.
            const past = () => this.shared.saving && open.unread <= UNREAD_MOST;
            return this.paused(() => open.writable() || past()).then(write, error => { throw error.errno ? new Refusal(E.INTR) : error; });
          }
        }
        if (open.kind === 'stream') write();
        if (open.offered) return this.paused(() => open.ended || !open.handler.unsent()).then(() => { if (open.failed) refuse(E.INVAL); }, error => { open.failed = open.ended = true; open.close(); throw error; });
        if (open.kind === 'stream') return;
        const {node} = this.file(fd, WRITES);
        if (open.flags & 1) open.at = node.bytes.size;
        const total = this.parts(list, count, (part, done) => node.bytes.write(part, open.at + done));
        open.at += total;
        touched(node);
        u32(at, total);
      },
      fd_pwrite: (fd, list, count, to, at) => {
        const {node} = this.file(fd, WRITES);
        touched(node);
        u32(at, this.parts(list, count, (part, done) => node.bytes.write(part, place(to) + done)));
      },
      fd_readdir: (fd, to, length, cookie, at) => {
        const open = this.descriptors.get(fd) ?? refuse(E.BADF);
        if (open.kind !== 'dir') refuse(E.NOTDIR);
        this.standing(open);
        this.obey(one => one.gives(open.path, 'r'));
        // One list for one reading: a program may remove what it is told of.
        if (cookie === 0n || !open.list) open.list = this.children(open.path);
        let used = 0;
        for (let i = place(cookie); i < open.list.length && used < length; i++) {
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
        const process = given.match(/^\/?dev\/process\/(.*)$/s);
        if (process && this.descriptors.get(fd)?.path === '/') return u32(at, this.descriptor(this.process(process[1])));
        // One made anew and alone (O_EXCL) follows no link that has its name.
        const path = this.path(fd, name, length, (follow & 1) && (how & 5) !== 5);
        let node = this.nodes.get(path);
        if (node && (how & 5) === 5) refuse(E.EXIST);
        if (!node && !(how & 1)) refuse(E.NOENT);
        if (!node) this.changes(path);
        // A directory opens for the names under it, and is read only where `fd_readdir` lets it.
        if (node?.kind !== 'dir' && node?.kind !== 'device') {
          const needs = (rights & READS ? 'r' : '') + (rights & (WRITES | ALLOCATES | SIZES) || how & 8 ? 'w' : '');
          this.obey(one => one.gives(path, needs) || (needs === 'r' && one.program === path));
        }
        if (node?.kind === 'link') refuse(E.LOOP);
        if ((how & 2) && node && node.kind !== 'dir') refuse(E.NOTDIR);
        node ??= this.make(path, 'file');
        this.making = undefined;
        if (node.kind === 'dir') return u32(at, this.descriptor({kind: 'dir', node, path, by: this, flags}));
        if (node.url) return this.answered(path, `${node.url}?${rights & READS ? 'r' : ''}${rights & WRITES ? 'w' : ''}`, flags, at);
        if (node.kind === 'device') return u32(at, this.descriptor({kind: 'device', node, flags}));
        if (how & 8) { node.bytes.resize(0); touched(node); }
        u32(at, this.descriptor({kind: 'file', node, path, by: this, at: 0, flags, rights}));
      },
      path_filestat_get: (fd, follow, name, length, at) => { const node = this.found(this.path(fd, name, length, follow & 1)); this.stat(at, node.kind, node); },
      path_create_directory: (fd, name, length) => {
        const path = this.path(fd, name, length);
        if (this.nodes.has(path)) refuse(E.EXIST);
        this.changes(path);
        this.make(path, 'dir');
      },
      path_remove_directory: (fd, name, length) => {
        const path = this.named(fd, name, length), node = this.found(path);
        if (node.kind !== 'dir') refuse(E.NOTDIR);
        if (path === '/' || this.mounts.some(mount => mount.path === path)) refuse(E.INVAL);
        this.changes(path);
        if (this.children(path).length > 0) refuse(E.NOTEMPTY);
        if (node.url) return this.removed(path, node);
        this.drop(path, node);
      },
      path_unlink_file: (fd, name, length) => {
        const path = this.named(fd, name, length), node = this.found(path);
        if (node.kind === 'dir') refuse(E.ISDIR);
        this.changes(path);
        if (node.bytes instanceof PartedBytes) refuse(E.ROFS);
        this.drop(path, node);
      },
      path_rename: (fd, name, length, other, to, size) => {
        const from = this.named(fd, name, length), into = this.named(other, to, size), node = this.found(from), old = this.nodes.get(into);
        if (from === into) return;
        if (node.kind !== 'dir' && this.text(to, size).endsWith('/')) refuse(E.NOTDIR);
        this.place(into);
        for (const path of [from, into]) this.changes(path, node.kind === 'dir');
        // Nothing gains a right by its move, as Landlock has it.
        this.obey(one => ['r', 'w', 'x', 'c'].every(letter => one.gives(from, letter) || !one.gives(into, letter)), E.XDEV);
        if (node.bytes instanceof PartedBytes || old?.bytes instanceof PartedBytes) refuse(E.ROFS);
        if (into.startsWith(from + '/') || this.mounts.some(mount => within(mount.path, from) || within(mount.path, into))) refuse(E.INVAL);
        if (this.store(into).store !== this.store(from).store) refuse(E.XDEV);
        if (old && (old.kind === 'dir') !== (node.kind === 'dir')) refuse(old.kind === 'dir' ? E.ISDIR : E.NOTDIR);
        if (old?.kind === 'dir' && this.children(into).length > 0) refuse(E.NOTEMPTY);
        for (const [path, one] of node.kind === 'dir' ? [...this.nodes].filter(([path]) => path === from || path.startsWith(from + '/')) : [[from, node]]) {
          const moved = into + path.slice(from.length);
          one.store.move(one.bytes, this.store(path).within, this.store(moved).within);
          this.nodes.delete(path);
          this.nodes.set(moved, one);
          if (path === from) one.changed = Date.now();
        }
        // A directory that some program holds open goes with its name.
        for (const {host} of this.shared.table.values()) {
          for (const open of host?.descriptors.values() ?? []) {
            if (open.kind === 'dir' && (open.path === from || open.path.startsWith(from + '/'))) open.path = into + open.path.slice(from.length);
          }
        }
        if (old) {
          old.store.remove(old.bytes, null);
          old.dropped = true;
          this.unused(old);
        }
      },
      path_symlink: (from, size, fd, name, length) => {
        const path = this.path(fd, name, length), target = this.bytes(from, size).slice();
        if (this.nodes.has(path)) refuse(E.EXIST);
        if (size === 0) refuse(E.NOENT);
        this.changes(path);
        this.making = undefined;
        const node = this.make(path, 'link');
        try { node.bytes.write(target, 0); } catch (error) { this.drop(path, node); throw error; }
      },
      path_readlink: (fd, name, length, to, size, at) => {
        const node = this.found(this.path(fd, name, length));
        if (node.kind !== 'link') refuse(E.INVAL);
        u32(at, node.bytes.read(this.bytes(to, size), 0));
      },
      // Asked by poll(2) of what is ready, and by a sleep in C. A wait pauses the program, or holds its worker, which then asks again by itself. Where there is
      // neither, a sleep holds the thread, and a wait for a descriptor is refused: nothing would come meanwhile.
      poll_oneoff: (list, to, count, at) => {
        const view = this.view, asks = [];
        let first = null, events;
        for (let i = 0; i < count; i++) {
          const one = list + 48 * i, tag = view.getUint8(one + 8), said = view.getBigUint64(one, true);
          if (tag === 0) {
            const clock = view.getUint32(one + 16, true), given = view.getBigUint64(one + 24, true);
            const until = view.getUint16(one + 40, true) & 1 ? given : now(clock) + given;
            if (!first || until < first.until) first = {clock, until, said};
          } else asks.push({said, tag, fd: view.getUint32(one + 16, true)});
        }
        const look = () => {
          events = asks.flatMap(({said, tag, fd}) => {
            const open = this.descriptors.get(fd), ready = !open || open.kind !== 'stream' || (tag === 1 ? open.readable() : open.writable()) || open.failed;
            return ready ? [{said, tag, errno: !open ? E.BADF : open.failed || 0, bytes: open?.unread ?? 1, closed: open?.ended && !open.unread}] : [];
          });
          return events.length > 0;
        };
        const late = () => ({said: first.said, tag: 0, errno: 0, bytes: 0, closed: false});
        const left = () => first ? Number(first.until - now(first.clock)) / 1e6 : Infinity;
        const answer = () => {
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
        };
        if (!look() && asks.length > 0 && !this.shared.worker && left() > 0) {
          if (!this.pauses) refuse(E.DEADLK);
          return this.waits(asks.map(({fd, tag}) => [fd, tag === 1 ? POLL_IN : POLL_OUT]), performance.now() + left(), true).then(signalled => {
            if (this.stopped) throw this.stopped;
            if (!look() && signalled) refuse(E.INTR);
            if (events.length === 0 && first) events.push(late());
            answer();
          });
        }
        if (events.length === 0 && first) {
          events.push(late());
          // One in a worker sleeps there, before it asks.
          if (this.pauses && left() > 0) return this.sleeps(left).then(answer);
          // In a Worker no clock moves while the thread is held: the sleep is over then, as it would never be.
          for (let last = 0n, still = 0; !this.shared.worker && last < first.until && still < 1e6;) {
            const at = now(first.clock);
            still = at === last ? still + 1 : 0;
            last = at;
          }
        }
        answer();
      },
    };
    const errno = error => {
      if (error instanceof Refusal) return error.errno;
      // A buffer too large to make, and what the browser refuses of its storage.
      if (error instanceof RangeError || error.name === 'QuotaExceededError') return E.NOSPC;
      if (error instanceof DOMException) return E.IO;
      throw error;
    };
    const guarded = call => (...words) => {
      try { return call(...words)?.then(() => E.OK, errno) ?? E.OK; } catch (error) { return errno(error); }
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
