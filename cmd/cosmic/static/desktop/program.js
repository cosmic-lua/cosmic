// Runs one cosmic program of the terminal, as a process of its own: an instance with its own memory and a copy of the
// tab's files. It ends when this worker does. The page opens its streams and keeps what it changes.
import {Host, PartedBytes} from './host.mjs';

const streams = new Map(), kept = new Map(), modes = new Map(), encoder = new TextEncoder();
// The page is told of each file that is opened to be read before all that comes after it: one may be an agent's.
const opened = new Set(), READS = 2n, WRITES = 64n, hold = Host.prototype.hold;
Host.prototype.hold = function (fd, open) {
  const name = open.kind === 'file' && open.path && BigInt(open.rights) & READS ? outside(open.path) : null;
  if (name) opened.add(name);
  if (open.kind === 'file' && open.path && BigInt(open.rights) & WRITES && beyond(open.path)) held.delete(open.path);
  return hold.call(this, fd, open);
};
const send = message => {
  if (opened.size) { self.postMessage({opened: [...opened]}); opened.clear(); }
  self.postMessage(message);
};
let next = 0, agent = false, host, database;

function remote(url, stream, held = false, named = true) {
  // What the shell starts reads the files as the shell left them.
  if (/exec:/.test(url)) changes();
  const id = ++next;
  streams.set(id, stream);
  send({open: id, url, held, named});
  return {
    // Whoever is told that a file is written finds it.
    write(bytes) { if (/^unix:/.test(url) || (agent && /^in:/.test(url)) || (/\bprompt:/.test(url) && bytes[0] === 65)) changes(); send({write: id, bytes: bytes.slice()}); },
    close() { streams.delete(id); send({close: id}); },
  };
}

/** Where a file of the tab is for a program: in its working directory, or, for a name that begins `.root/`, in the home
 *  directory, which holds what programs keep for themselves. */
const HERE = '/home/tab/', HOME = '/root/', KEPT = '.root/';
const inside = path => path.startsWith(KEPT) ? HOME + path.slice(KEPT.length) : HERE + path;
const outside = path => path.startsWith(HERE) ? path.slice(HERE.length) : path.startsWith(HOME) && !path.startsWith(HOME + '.cache/') ? KEPT + path.slice(HOME.length) : null;

/** Whether `path` is a file of this program alone, which the page never sees, and which files it had there so far. */
const beyond = path => outside(path) === null && path !== '/cosmic.db', held = new Map();
let away = false;

/** Where a build of cosmic's own tree keeps what it compiled. The page gives what is there at first (`builds` in kernel.js). */
const BUILDS = '/root/.cache/cosmic/build/cache.db';

const PROMPT = encoder.encode('\x1b]133;A'), prompts = bytes => { for (let at = bytes.indexOf(27); at >= 0; at = bytes.indexOf(27, at + 1)) if (PROMPT.every((byte, i) => bytes[at + i] === byte)) return true; return false; };
const NONE = new Uint8Array(), contents = node => node.bytes.bytes.subarray(0, node.bytes.size);
const same = (a, b) => a.length === b.length && a.every((byte, i) => byte === b[i]);

/** Takes a file that another program wrote, or removed, but leaves one that this program has open or has changed. */
function take(name, bytes, mode) {
  const path = inside(name).replace(/\/$/, ''), node = host.nodes.get(path), was = kept.get(name);
  if (name.endsWith('/')) { if (bytes) { host.parents(path + '/'); kept.set(name, NONE); } else kept.delete(name); return; }
  if (node && (node.kind !== 'file' || node.users > 0 || !was || !same(contents(node), was))) return;
  if (!bytes) { if (node) host.nodes.delete(path); kept.delete(name); modes.delete(name); return; }
  const {store} = host.store(path), fresh = store.create();
  fresh.write(bytes, 0);
  host.parents(path); host.nodes.set(path, host.node('file', fresh, store, mode ?? node?.mode)); kept.set(name, bytes);
  // One that this program chose meanwhile is still to be told.
  if (mode !== undefined || !modes.has(name)) modes.set(name, host.nodes.get(path).mode);
}

/** Removes the folders that are empty now that another program took `names` out of them, but for those in `stay`. */
function empties(names, stay) {
  const above = path => path.slice(0, path.lastIndexOf('/')), has = new Map();
  for (const path of host.nodes.keys()) has.set(above(path), (has.get(above(path)) ?? 0) + 1);
  for (const name of names) for (let at = name.endsWith('/') ? inside(name).slice(0, -1) : above(inside(name)); at.startsWith(HERE) && !has.get(at) && !kept.has(outside(at) + '/') && !stay.has(outside(at) + '/') && host.nodes.get(at)?.kind === 'dir'; at = above(at)) {
    host.nodes.delete(at); has.set(above(at), has.get(above(at)) - 1);
  }
}

/** The bytes that `changes` last found at each path, and how often they had changed. */
let found = new Map();
/** Tells the page what the program changed since the last time. What did not change is not read, as a clone of cosmic is 100 MB. */
function changes() {
  const known = found;
  found = new Map();
  const put = [], gone = [], seen = new Set();
  const parents = new Set();
  for (const path of host.nodes.keys()) parents.add(path.slice(0, path.lastIndexOf('/')));
  for (const [path, node] of host.nodes) {
    // A directory is kept while it is empty, as a name that ends in a slash.
    const empty = node.kind === 'dir' && path.startsWith(HERE) && !parents.has(path);
    // One that is open may get more after this.
    if (node.kind === 'file' && held.get(path) !== node && beyond(path)) { away = true; if (!node.users) held.set(path, node); }
    const name = empty ? outside(path) + '/' : node.kind === 'file' && node.bytes ? outside(path) : null;
    if (!name) continue;
    seen.add(name);
    const last = known.get(path);
    if (!empty) found.set(path, {bytes: node.bytes, count: node.bytes.changes});
    if (!empty && last?.bytes === node.bytes && last.count === node.bytes.changes && kept.has(name) && modes.get(name) === node.mode) continue;
    const bytes = empty ? NONE : contents(node), was = kept.get(name);
    if (was && same(was, bytes) && (empty || modes.get(name) === node.mode)) continue;
    const now = bytes.slice();
    kept.set(name, now);
    // A mode is told where the program chose it: another may have chosen since.
    put.push(empty || modes.get(name) === node.mode ? [name, now] : [name, now, node.mode]);
    if (!empty) modes.set(name, node.mode);
  }
  for (const name of kept.keys()) if (!seen.has(name)) { kept.delete(name); modes.delete(name); gone.push(name); }
  if (put.length || gone.length || away) send({put, gone, away});
  away = false;
}

self.onmessage = async ({data}) => {
  if (data.mark) return host.stdin.mark();
  if (data.input) return data.input.length ? host.stdin.push(data.input) : host.stdin.end();
  if (data.blob) return database.take(data.part, data.blob);
  if (data.changes) {
    // What goes makes room for what comes, as a file may take the name of a folder.
    const gone = data.changes.filter(([, bytes]) => !bytes), put = data.changes.filter(([, bytes]) => bytes);
    for (const change of gone) take(...change);
    if (gone.length) empties(gone.map(([name]) => name), new Set(put.map(([name]) => name)));
    for (const change of put) take(...change);
    return;
  }
  if (data.stream) {
    const stream = streams.get(data.stream);
    if (data.opened) stream?.opened();
    if (data.bytes) stream?.push(data.bytes);
    if (data.why) stream?.fail(data.why); else if (data.end) stream?.end();
    return;
  }
  const {module, database: {index, parts}, args: [name, ...words], env, files, given = {}, terminal} = data, schemes = {};
  for (const name of ['unix', 'exec', 'in', 'out', 'err', 'interrupt', 'complete', 'drawn', 'prompt']) schemes[name] = remote;
  // These lead to the host and port that they name, which a policy may hold a program to.
  for (const name of ['tcp', 'tls', 'ws', 'wss']) schemes[name] = Object.assign((...how) => remote(...how), {direct: true});
  agent = words[0] === 'agent';
  database = new PartedBytes(index, parts, text => send({out: encoder.encode(text), fd: 2}));
  const at = {'/cosmic.db': database, ...given};
  for (const [name, bytes] of files) { kept.set(name, bytes); if (!name.endsWith('/')) at[inside(name)] = bytes.slice(); }
  host = new Host({args: [name, '--database', '/cosmic.db', ...words], env, files: at, schemes, out: (fd, bytes) => {
    // A shell that asks for the next line is done with the files of the last.
    // So is an agent once its turn ends, after which its program may be let go.
    // And a worker of an agent's, with each answer.
    // And an app, whose window may close once it shows what was done (views.js).
    if (prompts(bytes) || (env.COSMIC_WINDOW && fd === 1) || (agent && words[1] === 'worker' && fd === 1) || (agent && words[1] === 'rpc' && /"type":\s*"end"/.test(new TextDecoder().decode(bytes)))) changes();
    send({out: bytes.slice(), fd});
  }});
  host.parents(HERE); host.parents(HOME);
  if (given[BUILDS]) {
    host.nodes.get(BUILDS).mode = 0o600;
    for (let at = BUILDS.lastIndexOf('/'); at > HOME.length; at = BUILDS.lastIndexOf('/', at - 1)) host.nodes.get(BUILDS.slice(0, at)).mode = 0o700;
  }
  for (const [name, , mode] of files) if (name.endsWith('/')) host.parents(inside(name)); else { const node = host.nodes.get(inside(name)); node.mode = mode ?? node.mode; modes.set(name, node.mode); }
  for (const [path, node] of host.nodes) held.set(path, node);
  host.stdin.opened();
  // How much it reads is told as it ends. What is typed comes as a terminal gives it: a read ends with the line, and the
  // rest is for whoever reads next.
  const {stdin} = host, read = stdin.read;
  let took = 0;
  stdin.read = (into, done) => {
    const [first] = stdin.chunks, end = terminal && first ? first.indexOf(10) + 1 || first.length : 0;
    if (end && done) return 0;
    const got = read.call(stdin, end ? into.subarray(0, end) : into, done);
    took += got;
    return got;
  };
  const timer = setInterval(changes, 1000);
  let status;
  try { status = await host.run(module); } catch (error) {
    send({out: encoder.encode(`${error?.message ?? error}\n`), fd: 2});
    status = 134;
  }
  clearInterval(timer);
  changes();
  send({exit: status, read: took});
};
