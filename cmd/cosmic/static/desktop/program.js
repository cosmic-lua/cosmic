// Runs one cosmic program of the terminal, as a process of its own: an instance with its own memory and a copy of the
// tab's files. It ends when this worker does. The page opens its streams and keeps what it changes.
import {LINK} from './bytes.js';
import {BlobBytes, Host, PartedBytes, Policy} from './host.mjs';
import {Surfaces} from './surface.js';

const streams = new Map(), kept = new Map(), encoder = new TextEncoder();
const send = message => self.postMessage(message);
let next = 0, agent = false, host, database, surfaces = null;

function remote(url, stream, held = false, named = true) {
  const id = ++next;
  let unsent = 0;
  streams.set(id, stream); stream.breaks = url === 'interrupt:';
  send({open: id, url, held, named});
  return {
    // Of an offered file, whose page says when it has done what was written.
    unsent: () => unsent, done() { unsent--; stream.host.shared.changed(); },
    // Whoever is told that a file is written finds it.
    write(bytes) { if (/^unix:/.test(url) || (agent && /^in:/.test(url)) || (/\bprompt:/.test(url) && bytes[0] === 65)) changes(); if (stream.offered) unsent++; send({write: id, bytes: bytes.slice()}); },
    close() { streams.delete(id); send({close: id}); },
  };
}

/** Where a file of the tab is for a program: in its working directory, or, for a name that begins `.root/`, in the home
 *  directory, which holds what programs keep for themselves. */
const HERE = '/home/tab/', HOME = '/root/', KEPT = '.root/';
const inside = path => path.startsWith(KEPT) ? HOME + path.slice(KEPT.length) : HERE + path;
const WINDOWS = '/dev/windows/', EVENTS = '/dev/events', KEYS = '/dev/keys', CLIPBOARD = '/dev/clipboard', BAR = '/dev/bar';
/** Where a program of the person's writes what it measures of itself (cosmic/measure.tl), for the page. */
const MEASURES = '/dev/measure';
const outside = path => path.startsWith(HERE) ? path.slice(HERE.length) : path.startsWith(HOME) && !path.startsWith(HOME + '.cache/') ? KEPT + path.slice(HOME.length) : null;

/** Where builds keep what they made. The page has it between two programs (`built` in kernel.js). */
const MADE = ['/tmp/cosmic/', '/root/.cache/cosmic/build/'];
let made = new Map();
/** Puts there what the last build left: each a path, that of a directory ending in a slash, a Blob, and what `place` has too. */
function builds(files) {
  for (const [path, blob, mode, at, ino] of files) {
    const bare = path.replace(/\/$/, ''), node = blob ? host.node(mode === LINK ? 'link' : 'file', new BlobBytes(blob), host.store(path).store, mode === LINK ? 0o777 : mode) : host.node('dir', null, host.store(path).store, mode);
    host.parents(path);
    if (at) node.time = node.changed = at;
    if (ino) node.inode = ino;
    host.nodes.set(bare, node);
    if (blob) made.set(path, known(node));
  }
}
/** What is there now for the next program, or null where this one left it as it was. */
function left() {
  const nodes = [...host.nodes].filter(([path, node]) => MADE.some(root => (path + '/').startsWith(root)) && (node.kind === 'dir' || node.bytes));
  const files = nodes.filter(([, node]) => node.kind !== 'dir');
  if (files.length === made.size && files.every(([path, node]) => same(node, made.get(path)))) return null;
  return nodes.map(([path, node]) => { const {bytes, mode, changed, inode} = node; return node.kind === 'dir' ? [path + '/', null, mode, changed, inode] : [path, bytes.blob ?? new Blob([bytes.bytes.subarray(0, bytes.size)]), mode_of(node), changed, inode]; });
}

const PROMPT = encoder.encode('\x1b]133;A'), prompts = bytes => { for (let at = bytes.indexOf(27); at >= 0; at = bytes.indexOf(27, at + 1)) if (PROMPT.every((byte, i) => bytes[at + i] === byte)) return true; return false; };
/** What each file and each empty directory was when the page last had it, by its name for the page: `bytes` and `count`, how
 *  often they had changed, and the `mode`. */
const mode_of = node => node.kind === 'link' ? LINK : node.mode;
const known = node => ({bytes: node.bytes, count: node.bytes?.changes, mode: mode_of(node)});
const same = (node, was) => !!was && node.bytes === was.bytes && node.bytes?.changes === was.count;

/** The mode of a file for which nobody chose one: a program is one that runs. */
const usual = blob => new FileReaderSync().readAsText(blob.slice(0, 16)) === 'SQLite format 3\0' ? 0o755 : 0o644;
/** Puts the file or the empty directory `name` of the page in the program's memory, with `mode`, or null where nobody chose one. `at` and
 *  `ino` are when it changed and its number, by which git and a build know a file that they have read. */
function place(name, blob, mode, at, ino, row) {
  const path = inside(name);
  host.parents(path);
  if (name.endsWith('/')) return void kept.set(name, {});
  const node = host.node(mode === LINK ? 'link' : 'file', new BlobBytes(blob, row), host.store(path).store, mode === LINK ? 0o777 : mode ?? usual(blob));
  if (at) node.time = node.changed = at;
  if (ino) node.inode = ino;
  host.nodes.set(path, node); kept.set(name, known(node));
}
/** Takes a file that another program wrote, or removed, but leaves one that this program has open or has changed. It has the
 *  mode that it had where `mode` is undefined. */
function take(name, blob, mode, at, ino) {
  const node = host.nodes.get(inside(name)), was = kept.get(name);
  if (!name.endsWith('/') && node && (!/^(file|link)$/.test(node.kind) || node.users > 0 || !same(node, was))) return;
  if (blob) {
    const chose = was && node?.kind === 'file' && mode_of(node) !== was.mode;
    place(name, blob, mode === undefined && node?.kind === 'file' ? node.mode : mode, at, ino);
    // A mode that this program chose meanwhile stays, and is still to be told.
    if (chose) host.nodes.get(inside(name)).mode = node.mode;
  } else { kept.delete(name); if (!name.endsWith('/')) host.nodes.delete(inside(name)); }
}

/** Offers the events of the desktop, its keys and the clipboard, and the files `names` of each window `id` in `rows`, and takes back all others. */
function windows(rows) {
  if (!Host.PAUSES) return;
  host.parents(WINDOWS);
  if (!host.nodes.has(EVENTS)) { host.offer(EVENTS, 'window:events', true, true); host.offer(KEYS, 'window:keys'); host.offer(CLIPBOARD, 'window:clipboard', true); host.offer(BAR, 'window:bar'); }
  const all = new Set(rows.flatMap(([id, names]) => [WINDOWS + id, ...names.map(name => `${WINDOWS}${id}/${name}`)]));
  for (const path of [...host.nodes.keys()]) if (path.startsWith(WINDOWS) && !all.has(path)) host.nodes.delete(path);
  // What is said there may be long in coming.
  for (const [id, names] of rows) for (const name of names) if (!host.nodes.has(`${WINDOWS}${id}/${name}`)) host.offer(`${WINDOWS}${id}/${name}`, `window:${id}/${name}`, name === 'session');
  for (const [id] of rows) host.offer_removal(WINDOWS + id, `window:${id}`);
}

/** Offers the tailnet as files (net.js): how it stands, and the `machines` that it has now, or null where the tab is on none. */
function net(machines) {
  if (!Host.PAUSES) return;
  if (!host.nodes.has('/net/status')) host.offer('/net/status', 'net:status');
  for (const path of [...host.nodes.keys()]) if (path.startsWith('/net/peers/') ? !machines?.includes(path.split('/')[3]) : !machines && path.startsWith('/net/listen')) host.nodes.delete(path);
  for (const name of machines ?? []) if (!host.nodes.has(`/net/peers/${name}`)) { host.offer(`/net/peers/${name}/status`, `net:peers/${name}/status`); host.offer_numbers(`/net/peers/${name}/tcp`, `net:peers/${name}/tcp`); }
  if (machines) host.offer_numbers('/net/listen', 'net:listen');
}

/** Removes the folders that are empty now that another program took `names` out of them, but for those in `stay`. */
function empties(names, stay) {
  const above = path => path.slice(0, path.lastIndexOf('/')), has = new Map();
  for (const path of host.nodes.keys()) has.set(above(path), (has.get(above(path)) ?? 0) + 1);
  for (const name of names) for (let at = name.endsWith('/') ? inside(name).slice(0, -1) : above(inside(name)); at.startsWith(HERE) && !has.get(at) && !kept.has(outside(at) + '/') && !stay.has(outside(at) + '/') && host.nodes.get(at)?.kind === 'dir'; at = above(at)) {
    host.nodes.delete(at); has.set(above(at), has.get(above(at)) - 1);
  }
}

/** Hands the page what the program measured since the last time. */
function measures() {
  const {bytes, size} = host.nodes.get(MEASURES)?.bytes ?? {};
  if (!size) return;
  send({measured: new TextDecoder().decode(bytes.subarray(0, size))});
  // Its next write makes it again.
  host.nodes.delete(MEASURES);
}

/** Tells the page what the program changed since the last time. */
function changes() {
  const put = [], gone = [], seen = new Set(), parents = new Set();
  for (const path of host.nodes.keys()) parents.add(path.slice(0, path.lastIndexOf('/')));
  for (const [path, node] of host.nodes) {
    // A directory is kept while it is empty, as a name that ends in a slash.
    const empty = node.kind === 'dir' && path.startsWith(HERE) && !parents.has(path);
    const name = empty ? outside(path) + '/' : /^(file|link)$/.test(node.kind) && node.bytes ? outside(path) : null;
    if (!name) continue;
    seen.add(name);
    const was = kept.get(name);
    if (empty ? was : same(node, was) && was.mode === mode_of(node)) continue;
    const {bytes, size} = node.bytes ?? {};
    // A mode is told where the program chose it: another may have chosen since.
    put.push([name, empty ? new Blob([]) : node.bytes.blob ?? new Blob([bytes.subarray(0, size)]), ...(empty ? [] : [node.kind === 'file' && was?.mode === node.mode ? undefined : mode_of(node), node.changed, node.inode])]);
    kept.set(name, empty ? {} : known(node));
  }
  for (const name of kept.keys()) if (!seen.has(name)) { kept.delete(name); gone.push(name); }
  if (put.length || gone.length) send({put, gone});
}

/** The programs that the page runs for this one, each in a worker of its own (`away` in core/wasm/host.mjs). */
const others = new Map();
let begun = 0;
/** Has the page run `asked`, which gets the files as they are now. */
const away = asked => heard => {
  changes();
  const id = ++begun, tell = message => send({to: id, ...message});
  others.set(id, heard);
  send({start: id, ...asked});
  return {input: input => tell({input}), end: () => tell({input: new Uint8Array()}), kill: () => { others.delete(id); tell({kill: true}); }};
};

self.onmessage = async ({data}) => {
  if (data.mark) return host.stdin.mark();
  if (data.input) return data.input.length ? host.stdin.push(data.input) : host.stdin.end();
  if (data.surface !== undefined) return surfaces?.take(data);
  if (data.blob) return database.take(data.part, data.blob);
  if (data.changes) {
    // What goes makes room for what comes, as a file may take the name of a folder.
    const gone = data.changes.filter(([, blob]) => !blob), put = data.changes.filter(([, blob]) => blob);
    for (const change of gone) take(...change);
    if (gone.length) empties(gone.map(([name]) => name), new Set(put.map(([name]) => name)));
    for (const change of put) take(...change);
    return;
  }
  if (data.windows && host) return windows(data.windows);
  if ('machines' in data && host) return net(data.machines);
  if (data.from) {
    const heard = others.get(data.from);
    if (data.bytes) return heard?.said(data.fd, data.bytes);
    others.delete(data.from);
    return heard?.over(data.over, data.read);
  }
  if (data.stream) {
    const stream = streams.get(data.stream);
    if (data.opened) stream?.opened();
    if (data.done) stream?.handler.done();
    if (data.bytes) { if (stream?.breaks) host.breaks(); stream?.push(data.bytes); }
    if (data.why) stream?.fail(data.why); else if (data.end) stream?.end();
    return;
  }
  const {module, database: {index, parts}, args: [name, ...words], env, files, built, given = {}, terminal, policies = []} = data, schemes = {};
  for (const name of ['unix', 'interrupt', 'complete', 'jobs', 'drawn', 'prompt', 'window', 'net', 'hidden']) schemes[name] = remote;
  // These lead to the host and port that they name, which a policy may hold a program to.
  for (const name of ['tcp', 'tls', 'ws', 'wss']) schemes[name] = Object.assign((...how) => remote(...how), {direct: true});
  agent = words[0] === 'agent';
  // One that measures itself elsewhere goes on with that.
  if (/\.tl$/.test(words[0]) && !env.COSMIC_MEASURE) env.COSMIC_MEASURE = MEASURES;
  // A window draws here, with no way by the page.
  if (env.COSMIC_WINDOW) surfaces = new Surfaces(line => host.stdin.push(encoder.encode(line + '\n')), text => send({out: encoder.encode(text + '\n'), fd: 2}), painted => send({painted}));
  database = new PartedBytes(index, parts, text => send({out: encoder.encode(text), fd: 2}));
  // The names of what the page itself does for a shell, where it finds programs.
  const page = (env.COSMIC_SHELL_PAGE ?? '').split(' ').filter(name => name && name !== 'cosmic').map(name => '/bin/' + name);
  const at = {'/cosmic.db': database, ...given, ...Object.fromEntries(page.map(path => [path, encoder.encode('#!page\n')]))};
  // What a shell runs, and what an agent starts beside itself, may be ended as it computes. What any other program starts has
  // the files that this one keeps to itself, as a build and its tests do, and runs here. So does a program that is a file.
  const leaves = words[0] === 'sh' || (agent && words[1] !== 'worker');
  host = new Host({args: [name, '--database', '/cosmic.db', ...words], env, files: at, schemes, policies: policies.map(text => new Policy(text)), away: asked => leaves && (asked.program === '/cosmic.db' || page.includes(asked.program)) ? away(asked) : null, out: (fd, bytes) => {
    if (surfaces && fd === 1 && !(bytes = surfaces.takes(bytes))) return;
    // A shell that asks for the next line is done with the files of the last.
    // So is an agent once its turn ends, after which its program may be let go.
    // And a worker of an agent's, with each answer.
    // And an app, whose window may close once it shows what was done (views.js).
    if (prompts(bytes) || (env.COSMIC_WINDOW && fd === 1) || (agent && words[1] === 'worker' && fd === 1) || (agent && words[1] === 'rpc' && /"type":\s*"end"/.test(new TextDecoder().decode(bytes)))) changes();
    send({out: bytes.slice(), fd});
  }});
  host.parents(HERE); host.parents(HOME);
  for (const path of page) host.nodes.get(path).mode = 0o755;
  builds(built);
  // A database may be a program, which starts only with a mode that lets it.
  const row = [];
  for (const [name, blob, mode, at, ino] of files) place(name, blob, mode, at, ino, row);
  windows(data.windows); net(data.machines);
  host.stdin.opened();
  // How much it reads is told as it ends. What is typed comes as a terminal gives it: a read ends with the line, and the
  // rest is for whoever reads next.
  const {stdin} = host, {read, back} = stdin;
  let took = 0;
  stdin.read = (into, done) => {
    const [first] = stdin.chunks, end = terminal && first ? first.indexOf(10) + 1 || first.length : 0;
    if (end && done) return 0;
    const got = read.call(stdin, end ? into.subarray(0, end) : into, done);
    took += got;
    return got;
  };
  stdin.back = bytes => { took -= bytes.length; back.call(stdin, bytes); };
  const timer = setInterval(() => { changes(); measures(); }, 1000);
  let status;
  try { status = await host.run(module); } catch (error) {
    send({out: encoder.encode(`${error?.message ?? error}\n`), fd: 2});
    status = 134;
  }
  clearInterval(timer);
  changes(); measures();
  send({exit: status, read: took, built: left(), memory: host.memory?.buffer.byteLength});
};
