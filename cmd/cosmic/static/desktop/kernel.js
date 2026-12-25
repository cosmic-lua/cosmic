// The page's part of a program's system calls: it starts programs, joins their streams to the tailnet, to the browser's
// own fetch or to one another, and keeps their files.
import {Runs} from './runs.js';
const encoder = new TextEncoder(), decoder = new TextDecoder();
export const from64 = text => Uint8Array.fromBase64?.(text) ?? Uint8Array.from(atob(text), c => c.charCodeAt(0));
export function to64(bytes) {
  if (bytes.toBase64) return bytes.toBase64();
  let text = '';
  for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
  return btoa(text);
}
/** The companies whose models `cosmic agent` asks (cmd/cosmic/tabos/ways.tl): where they are, and the variable of a program that holds
 *  a word in place of the key. */
const MODELS = {ANTHROPIC_API_KEY: 'api.anthropic.com', OPENAI_API_KEY: 'api.openai.com', OPENROUTER_API_KEY: 'openrouter.ai'};
// What a browser sets itself, or takes for a reason to ask the other site first.
const OWN_HEADERS = /^(host|connection|content-length|transfer-encoding|accept-encoding|user-agent|expect|te|keep-alive|upgrade|origin|referer|cookie|sec-.*|proxy-.*)$/;
/** The socket at which an agent finds the desktop, and the file that tells it so, beside the person's own servers; and the socket at which
 *  `cosmic tailscale` finds the tab's node, tailscaled's own. */
const DESKTOP = '/run/desktop.sock', TAILSCALED = '/var/run/tailscale/tailscaled.sock', SERVERS = '/run/servers.json', HERE = '/home/tab/', HOME = '/root/', BUILDS = '/root/.cache/cosmic/build/cache.db';
const REQUEST_MOST = 32 << 20, FILE_MOST = 24 << 20, SEND_MOST = 1 << 20, BUILDS_MOST_MS = 120_000, BUILDS_PART = 20 << 20;

/** Whether `host` is where a company's models are, which an agent itself reaches and what it starts does not. */
export const models = host => Object.values(MODELS).includes(host);

const joined = parts => {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
};

const VERSIONS = 5;
/** Where the version of a file that the person had is kept, once an agent changes it. */
export const before = path => '.old/' + path;
/** Where an older one goes. */
const version = (path, number) => `.old/.${number}/${path}`;

/** Whether the directory `at` is in a clone of cosmic, one of the `files`. */
function cosmics(at, files) {
  const names = new Set(files.map(([name]) => name));
  if (!(at + '/').startsWith(HERE)) return false;
  for (let base = (at + '/').slice(HERE.length); ; base = base.replace(/[^/]*\/$/, '')) {
    if (names.has(base + 'cmd/cosmic/main.tl') && names.has(base + 'bin/zig')) return true;
    if (!base) return false;
  }
}

export class Kernel {
  /** `cosmic(what, more)` asks the tab's own program, and `command` is the command line (parts.js). */
  constructor(cosmic, command) { Object.assign(this, {cosmic, command, conns: new Map(), early: [], dialing: 0, live: new Set(), files: new Map(), homes: new Set(), saving: Promise.resolve(), wrote: new Set(), noted: null}); }

  /** What a connection of the tailnet has to say. */
  conn({conn, body, why}) {
    const take = this.conns.get(conn);
    if (take) take(body == null ? null : from64(body), why); else if (this.dialing) this.early.push({conn, body, why});
    if (take && body == null) this.conns.delete(conn);
  }

  /** Ends every connection: the tab's node is gone. */
  cut() { for (const take of this.conns.values()) take(null, 'the tab left the tailnet'); this.conns.clear(); this.early = []; this.dialing = 0; }

  /** The tab's files, each read once for each time it was written. */
  async home() {
    await this.saving;
    // What is written or removed while the files are read.
    const late = new Map(); this.homes.add(late);
    try {
      const {files} = await this.cosmic('files'), now = new Map();
      for (const {path, at, size, mode} of files) {
        const was = this.files.get(path);
        const bytes = was?.at === at && was.bytes.length === size ? was.bytes : await this.bytes(path);
        // One may go while the others are read.
        if (bytes) now.set(path, {at, bytes, mode});
      }
      for (const [path, file] of late) if (file) now.set(path, file); else now.delete(path);
      this.files = now;
      return [...now].map(([path, {bytes, mode}]) => [path, bytes, mode]);
    } finally { this.homes.delete(late); }
  }
  /** Does `work` once all that was written before is kept, and before what comes after. What agents wrote is noted with it, as
   *  that is to be known after a reload too. */
  next(work) {
    const done = this.saving.then(async () => {
      if (this.noted === null) {
        this.noted = '[]';
        try { for (const path of JSON.parse((await this.cosmic('secret', {name: 'wrote'})).value || '[]')) this.wrote.add(path); this.noted = this.marks(); } catch {}
      }
      try { return await work(); } finally { await this.note(); }
    });
    this.saving = done.catch(() => {}); return done;
  }
  marks() { return JSON.stringify([...this.wrote]); }
  async note() { const now = this.marks(); if (now !== this.noted) await this.cosmic('secret', {name: 'wrote', value: now}).then(() => { this.noted = now; }, () => {}); }
  /** Writes a file, and gives it to every running program but `from`, which wrote it. */
  write(path, bytes, from) { return this.next(() => this.put(path, bytes, from)); }
  remove(path, from) { return this.next(() => this.drop(path, from)); }
  async put(path, bytes, from, mode) {
    this.free(path, from);
    if (bytes.length > FILE_MOST) throw new Error('a file here holds 24 MB at most');
    await this.keep(path, from);
    await this.cosmic('write', {path, body: to64(bytes), mode});
    this.told(path, bytes, from, mode);
  }
  async drop(path, from) {
    this.free(path, from);
    await this.keep(path, from);
    await this.cosmic('remove', {path});
    this.told(path, null, from);
  }
  /** Fails where an agent would change what is kept of the files that it changed. */
  free(path, from) { if (from?.inside && /^\.old(\/|$)/.test(path)) throw new Error('.old/ keeps what was there before: copy from it, and leave it as it is'); }
  told(path, bytes, from, mode = this.files.get(path)?.mode) {
    // Without `at`, `home` reads it again.
    const file = bytes && {bytes, mode};
    if (file) this.files.set(path, file); else this.files.delete(path);
    for (const late of this.homes) late.set(path, file);
    // All of one step is told in one: a program that hears of a part takes the rest for a change of its own.
    if (this.going) return void this.going.set(path, [bytes, mode, from]);
    for (const program of this.live) if (program !== from) program.tell([[path, bytes, mode]]);
    this.changed?.(path, from);
  }
  /** Does `work`, then tells what changed meanwhile. */
  async together(work) {
    const going = this.going = new Map();
    try { await work(); } finally {
      this.going = null;
      for (const program of this.live) { const its = [...going].filter(([, [, , by]]) => by !== program).map(([path, [bytes, mode]]) => [path, bytes, mode]); if (its.length) program.tell(its); }
      for (const [path, [, , by]] of going) this.changed?.(path, by);
    }
  }
  /** The bytes of `path`, or null where there is no such file. */
  async bytes(path) { return (await this.held(path))?.bytes ?? null; }
  /** The bytes of `path` and its mode, or null. */
  async held(path) {
    try { const {body, mode = 0o644} = await this.cosmic('read', {path}); return {bytes: from64(body), mode}; } catch (error) {
      if ((await this.cosmic('files')).files.some(file => file.path === path)) throw error;
      return null;
    }
  }
  /** Keeps what is in `path` before `from`, of an agent, changes it, once until somebody else writes it: older versions move
   *  on. What git and the programs keep for themselves has none. */
  async keep(path, from) {
    if (!from?.inside) return void this.wrote.delete(path);
    if (this.wrote.has(path) || /^\.root\/|(^|\/)\.git\/|\/$/.test(path)) return;
    const now = this.files.get(path), copy = async (path, {bytes, mode}) => { await this.cosmic('write', {path, body: to64(bytes), mode}); this.told(path, bytes, undefined, mode); };
    if (now) {
      for (let i = VERSIONS; i > 0; i--) { const held = this.files.get(i > 1 ? version(path, i - 1) : before(path)); if (held) await copy(version(path, i), held); }
      await copy(before(path), now); this.wrote.delete(before(path));
      from.theirs.add(path);
    }
    this.wrote.add(path);
  }
  /** Writes `path` as a page that an agent drew: whether that changed what was there. */
  async drawn(path, bytes) {
    const from = {inside: true, theirs: new Set()};
    await this.home(); await this.next(() => this.put(path, bytes, from));
    return from.theirs.size > 0;
  }
  /** Gives `path` and the version from before each other's place: whether `path` is now what an agent wrote, or null where the
   *  agent had removed it, and it is back. */
  undo(path) {
    return this.next(async () => {
      const old = before(path), was = await this.held(old), now = await this.held(path);
      if (!was) throw new Error(`there is no version of ${path} from before`);
      await this.cosmic('write', {path, body: to64(was.bytes), mode: was.mode});
      if (now) {
        try { await this.cosmic('write', {path: old, body: to64(now.bytes), mode: now.mode}); } catch (error) { await this.cosmic('write', {path, body: to64(now.bytes), mode: now.mode}); throw error; }
        this.told(old, now.bytes, undefined, now.mode);
      }
      // Whose each is goes with it.
      const agents = this.wrote.has(old), set = (path, on) => { if (on) this.wrote.add(path); else this.wrote.delete(path); };
      set(old, !!now && this.wrote.has(path)); set(path, agents);
      this.told(path, was.bytes, undefined, was.mode);
      return now ? agents : null;
    });
  }
  /** Keeps what `from` wrote and removed. */
  save(put, gone, say, from) {
    return this.next(async () => {
      let whole = true;
      // An empty directory of the old versions says that a program removed them: they stay.
      if (from.inside) put = put.filter(([path]) => path !== '.old/');
      // All is kept and noted first, so that a page that closes in the middle leaves no agent's text that passes for the person's.
      if (from.inside) { for (const path of [...put.map(([path]) => path), ...gone]) if (!/^\.old(\/|$)/.test(path)) await this.keep(path, from).catch(() => {}); await this.note(); }
      await this.together(async () => {
        for (const [path, bytes, mode] of put) await this.put(path, bytes, from, mode).then(() => from.lost.delete(path), error => { whole = false; from.lost.add(path); say(`${path} was not kept: ${error.message}\n`); });
        // A file moved to a name that is refused stays where it was.
        for (const path of gone) from.lost.delete(path);
        if (whole) for (const path of gone) await this.drop(path, from).catch(error => { if (path.endsWith('/')) return; from.lost.add(path); say(`${path} was not removed: ${error.message}\n`); });
      });
      const theirs = [...from.theirs]; from.theirs.clear();
      if (theirs.length) { say(`what was there before stays in ${theirs.slice(0, 5).map(before).join(' ')}${theirs.length > 5 ? ` and ${theirs.length - 5} more` : ''}\n`); from.agent?.changed(theirs); }
    });
  }

  /** What was compiled of cosmic's own tree, or null where the page has none: without it `cosmic test` there takes minutes.
   *  Each program gets it as it was published. What one adds goes to no other, as it is code that the next would run. */
  builds() {
    const whole = async () => {
      const parts = [], signal = AbortSignal.timeout(BUILDS_MOST_MS);
      // desktop/publish.sh cuts it: each part but the last is full. All of them, or nothing.
      do {
        const got = await fetch(new URL('builds.db.' + 'abcdefgh'[parts.length], import.meta.url), {signal});
        if (!got.ok) return null;
        parts.push(await got.blob());
      } while (parts.at(-1).size === BUILDS_PART);
      return new Blob(parts);
    };
    return this.compiled ??= whole().catch(() => { this.compiled = null; return null; });
  }

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did.
   *  `agent` is the agent (agent.js) whose program it is: the agent itself, or, with `inside`, one that the agent started.
   *  One that a program starts by itself has no `agent`, and is `guarded`, as what it starts is: no one is asked for it.
   *  `typed`: the shell of a terminal starts it, for the person.
   *  `terminal`: its input is what is typed, which a program reads a line at a time.
   *  `draws`: the columns and rows of the terminal that shows what it prints, which draws pictures. */
  start(words, {out, serve, env: own = {}, agent = null, inside = false, guarded = false, typed = false, draws, terminal = false}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], closers = new Map();
    let finish, live = false, over = false;
    const missed = [], git = typed && !agent && !inside && words[0] === 'git';
    const program = {git, words, shell: !!serve, lost: new Set(), theirs: new Set(), agent, inside, guarded: guarded || !!agent || (words.find((word, i) => !word.startsWith('-') && words[i - 1] !== '--database') === 'agent'), tell: changes => { if (live) worker.postMessage({changes}); else missed.push(changes); },
      done: new Promise(done => { finish = done; }),
      input: bytes => program.give({input: bytes}), give: message => { if (live) worker.postMessage(message); else waiting.push(message); },
      // Ctrl-D: what is read ends once, for whichever program reads.
      mark: () => program.give({mark: true}),
      end: () => program.input(new Uint8Array()),
      kill: (status = 130) => {
        if (over) return;
        over = true; this.live.delete(program);
        worker.terminate(); this.command.stop(worker);
        for (const close of closers.values()) close();
        children.stop();
        finish(status);
      },
    };
    // What it starts by itself, as an agent does its worker: held as it is.
    const children = new Runs(({argv: [, ...list]}, run) => {
      const child = this.start(list, {agent, inside: program.guarded, guarded: program.guarded, env: own, out: (bytes, fd) => run.said(fd === 2 ? 'err' : 'out', {bytes})});
      run.begun(child);
      return child.done;
    });
    this.live.add(program);
    const say = text => out(encoder.encode(text), 2);
    const writers = new Map();
    worker.onerror = event => { say(`the program did not start: ${event.message ?? 'no worker'}\n`); program.took = 0; program.kill(134); };
    worker.onmessage = ({data}) => {
      if (over) return;
      if (data.out) return void out(data.out, data.fd);
      if (data.put) return void this.save(data.put, data.gone, say, program);
      // A program whose file was refused did not do what it says it did.
      if ('exit' in data) return void this.saving.then(() => { program.took = data.read; program.kill(data.exit || (program.lost.size ? 5 : 0)); });
      if (data.write) return void writers.get(data.write)?.(data.bytes);
      if (data.close) { closers.get(data.close)?.(); closers.delete(data.close); writers.delete(data.close); return; }
      const id = data.open, to = message => { if (!over) worker.postMessage({stream: id, ...message}); };
      const fail = why => to({why}), url = String(data.url), [kind] = url.split(':', 1), rest = url.slice(kind.length + 1);
      const on = (write, close) => { writers.set(id, write); closers.set(id, close); };
      if (serve?.(kind, rest, to, on) || children.serve(kind, rest, to, on)) return;
      if (['tcp', 'tls', 'ws', 'wss'].includes(kind)) this.connect(kind, rest, program, to, on, data).catch(error => fail(error.message));
      else if (kind === 'unix' && rest === DESKTOP && (agent || !program.guarded)) {
        // A program of the person's does there what an agent may.
        if (!agent && !program.hand) { const hand = program.hand = this.hand(); hand.from = `a program, “cosmic ${words.join(' ').slice(0, 100)}”`; program.done.then(() => hand.end()); }
        this.desktop(agent ?? program.hand, to, on);
      }
      else if (kind === 'unix' && rest === TAILSCALED) this.tailscaled(program.guarded, to, on);
      else fail(kind === 'unix' ? 'this tab has no such service' : 'nothing answers here');
    };
    Promise.all([this.home(), this.cosmic('env', {git}), this.command.ready()]).then(async ([files, {env: held}]) => {
      if (over) return;
      const env = {TERM: 'dumb', HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', LANG: 'C.UTF-8', TZ: Intl.DateTimeFormat().resolvedOptions().timeZone ?? 'UTC', COSMIC_BUILD_CACHE: '0', COSMIC_BUILD_HOME: '/tmp/cosmic', ...held, ...own, ...(draws ? {TERM_PROGRAM: 'cosmic', COLUMNS: String(draws.columns), LINES: String(draws.rows)} : {})};
      // The shell hands on what it was started with, so this comes last.
      if (/^(build|check|fix|test)$/.test(words[0]) && cosmics(env.PWD, files)) env.COSMIC_BUILD_CACHE = BUILDS;
      const given = {}, mine = words.some(word => /^--mcp(=|$)/.test(word));
      if (agent && !inside && mine) say('the servers are those of --mcp alone, so the agent does not see the desktop\n');
      if (agent && !inside && !mine) {
        const config = (env.XDG_CONFIG_HOME || env.HOME + '/.config') + '/cosmic/mcp.json', name = config.startsWith(HERE) ? config.slice(HERE.length) : config.startsWith(HOME) ? '.root/' + config.slice(HOME.length) : '';
        const found = files.find(([path]) => path === name);
        let own = {};
        if (found) try { own = JSON.parse(decoder.decode(found[1])); if (own?.constructor !== Object) throw new Error('it is no object'); } catch (error) { say(`${config} is left out: ${error.message}\n`); }
        given[SERVERS] = encoder.encode(JSON.stringify({...own, servers: {...own.servers, desktop: {socket: DESKTOP, description: await agent.about(files.map(([path]) => path), words.some(word => /^(resume|--(continue|session|fork)(=.*)?)$/.test(word)))}}}));
        words = [...words.slice(0, 2), '--mcp', SERVERS, ...words.slice(2)];
      }
      if (env.COSMIC_BUILD_CACHE === BUILDS) {
        const builds = await this.builds();
        if (builds) given[BUILDS] = new Uint8Array(await builds.arrayBuffer());
      }
      // What an agent starts asks no model.
      if (inside) for (const name of Object.keys(MODELS)) delete env[name];
      await this.command.start(worker, {args: ['cosmic', ...words], env, files, given, terminal});
      if (over) return this.command.stop(worker);
      live = true;
      for (const changes of missed) worker.postMessage({changes});
      for (const message of waiting) worker.postMessage(message);
    }).catch(error => { say(`cosmic did not start: ${error.message}\n`); program.kill(134); });
    return program;
  }

  /** Which way leads to `host`, a plain one: 'node' or 'browser'. The tab's own program knows (cmd/cosmic/tabos/ways.tl). */
  async route(host, agent = false, git = false) { return (await this.cosmic('way', {host, agent, git})).way; }
  /** The desktop, for `agent`: a message of MCP a line, each way. */
  desktop(agent, to, on) {
    const text = new TextDecoder();
    let left = '', open = true;
    on(bytes => {
      const lines = (left + text.decode(bytes, {stream: true})).split('\n');
      left = lines.pop();
      for (const line of lines) if (line.trim()) (agent.over.signal.aborted ? Promise.reject(new Error('the agent has ended')) : this.saving.then(() => this.cosmic('desktop', {agent: agent.id, line}))).then(got => { if (open && got.line) to({bytes: encoder.encode(got.line + '\n')}); }, error => { if (open) to({why: error.message}); });
    }, () => { open = false; });
    to({opened: true});
  }

  /** Opens a program's connection. One that is `held` to it, by a policy of its own, is led to no other host, and to a machine
   *  of the tailnet only where it is `named`. A WebSocket is always the browser's. An agent has the models alone, and what it started has nothing, until the person says
   *  yes to a host: a machine of the tailnet would take it for the person, and any other could be told what it read. */
  async connect(kind, rest, program, to, on, {held = false, named = true} = {}) {
    const early = [], {agent, inside} = program, gone = new AbortController();
    let write = bytes => early.push(bytes), close = () => { close = null; gone.abort(); };
    on(bytes => write(bytes), () => close?.());
    const socket = kind === 'ws' || kind === 'wss' ? new URL(`${kind}:${rest}`) : null, tls = kind === 'tls' || kind === 'wss';
    const at = socket ? `${socket.hostname}:${socket.port || (tls ? 443 : 80)}` : rest, cut = at.lastIndexOf(':'), host = plain(at.slice(0, cut)), port = Number(at.slice(cut + 1));
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('not a port: ' + rest);
    if (kind === 'ws' && !/^(127\.0\.0\.1|localhost)$/.test(host)) throw new Error(`${host}: the browser opens a WebSocket that is not encrypted to this computer alone: use wss`);
    // Asked before the name is looked up, which may tell the name to others.
    if (program.guarded && !(kind === 'tls' && !inside && port === 443 && models(host))) {
      if (!agent) throw new Error('an agent that a program starts reaches the models alone; one that you start in a terminal can ask you for more');
      await agent.reach(host, port, tls, gone.signal);
    }
    const way = await this.route(host, program.guarded, program.git);
    if (close === null) return;
    // An exit node's way is refused with that of a machine, as they are one here.
    if (!named && !(tls && way === 'browser')) throw new Error(`${host}: a grant of every host gives none that this tab's network reaches: name it in the grant`);
    const then = (writes, closes) => { write = writes; close = closes; };
    if (socket) {
      const stream = {open: false, opened: () => { stream.open = true; to({opened: true}); }, push: bytes => to({bytes}), end: () => to({end: true}), fail: why => to({why})};
      const {webSocket} = await import('./host.mjs');
      if (close === null) return;
      const made = webSocket(socket.href, stream);
      then(bytes => {
        made.write(bytes);
        if (made.unsent() > REQUEST_MOST) { made.close(); stream.fail(`more than ${REQUEST_MOST >> 20} MB wait to be sent`); }
      }, made.close);
    } else if (tls && way === 'browser') this.browser({host, port, agent: program.guarded || held, keyed: program.guarded && !inside, git: program.git}, to, then); else this.tcp({host, port, agent: program.guarded, git: program.git}, to, then, tls);
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** One request to the tab's node, as tailscaled takes it at its socket, and the answer. */
  tailscaled(agent, to, on) {
    const text = new TextDecoder();
    let request = '';
    on(bytes => {
      if (request === null) return;
      request += text.decode(bytes, {stream: true});
      if (!request.includes('\r\n\r\n')) return;
      this.cosmic('localapi', {request, agent}).then(({reply}) => { to({bytes: encoder.encode(reply)}); to({end: true}); }, error => to({why: error.message}));
      request = null;
    }, () => {});
    to({opened: true});
  }

  /** A connection by the tab's node, to a machine of the tailnet, or through the WireGuard tunnel or the exit node, which speaks TLS there where `tls` is set. */
  tcp(site, to, on, tls = false) {
    const early = [];
    let conn, closed = false, turn = Promise.resolve();
    const send = bytes => { for (let at = 0; at < bytes.length; at += SEND_MOST) piece(bytes.subarray(at, at + SEND_MOST)); };
    const piece = bytes => { turn = turn.then(() => this.cosmic('send', {conn, body: to64(bytes)})).catch(error => to({why: error.message})); };
    on(bytes => conn === undefined ? early.push(bytes) : send(bytes), () => { closed = true; if (conn !== undefined) { this.conns.delete(conn); turn.finally(() => this.cosmic('send', {conn}).catch(() => {})); } });
    this.dialing++;
    this.cosmic('dial', {...site, tls}).then(got => {
      conn = got.conn;
      const held = this.early.filter(one => one.conn === conn);
      if (!--this.dialing) this.early = [];
      if (closed) return this.cosmic('send', {conn});
      const take = (bytes, why) => to(bytes ? {bytes} : why ? {why} : {end: true});
      this.conns.set(conn, take);
      to({opened: true});
      for (const one of held) this.conn(one);
      for (const bytes of early) send(bytes);
    }, error => { this.dialing = Math.max(0, this.dialing - 1); to({why: error.message}); });
  }

  /** An https request, in the words of HTTP/1.1, which the browser makes: one for each stream. */
  browser(site, to, on) {
    const stop = new AbortController();
    let held = [], size = 0, head = null, sent = false;
    const take = bytes => {
      if (sent) return;
      held.push(bytes); size += bytes.length;
      if (size > REQUEST_MOST) { sent = true; return to({why: 'a request of more than 32 MB'}); }
      if (!head) {
        const all = joined(held), end = decoder.decode(all.subarray(0, 65536)).indexOf('\r\n\r\n');
        if (end < 0) return;
        const [line, ...lines] = decoder.decode(all).slice(0, end).split('\r\n'), [method, path] = line.split(' ');
        const headers = lines.map(one => [one.slice(0, one.indexOf(':')).toLowerCase(), one.slice(one.indexOf(':') + 1).trim()]);
        head = {method, path, headers, chunked: headers.some(([name, value]) => name === 'transfer-encoding' && /chunked/i.test(value)),
          length: Number(headers.find(([name]) => name === 'content-length')?.[1] ?? 0)};
        const start = encoder.encode(decoder.decode(all).slice(0, end + 4)).length;
        held = [all.subarray(start)];
      }
      const all = joined(held), body = head.chunked ? unchunked(all) : all.length >= head.length ? all.subarray(0, head.length) : null;
      held = [all];
      if (!body) return;
      sent = true;
      this.fetched(site, head, body, to, stop.signal);
    };
    on(bytes => { try { take(bytes); } catch (error) { sent = true; to({why: error.message}); } }, () => stop.abort());
    to({opened: true});
  }
  async fetched({host, port, agent, keyed, git}, {method, path, headers}, body, to, signal) {
    try {
      // A path that does not begin as one would go on with the host's name.
      if (!path?.startsWith('/')) throw new Error('not a path: ' + path);
      const url = new URL(`https://${host.includes(':') ? `[${host}]` : host}:${port}${path}`), kept = new Headers();
      // The tab's own program puts a key in, where the program holds the word for one and may send it there.
      const {headers: sent, secret} = await this.cosmic('request', {origin: url.origin, path: url.pathname, method, git, keyed, headers: headers.filter(([name]) => !OWN_HEADERS.test(name))});
      for (const [name, value] of sent) kept.append(name, value);
      const answer = await fetch(url, {method, headers: kept, body: method === 'GET' || method === 'HEAD' ? undefined : body, signal,
        credentials: 'omit', referrerPolicy: 'no-referrer', redirect: secret || agent ? 'error' : 'follow'});
      let text = `HTTP/1.1 ${answer.status} ${answer.statusText || 'OK'}\r\nconnection: close\r\n`;
      for (const [name, value] of answer.headers) if (!/^(content-length|content-encoding|transfer-encoding|connection)$/.test(name)) text += `${name}: ${value}\r\n`;
      to({bytes: encoder.encode(text + '\r\n')});
      if (answer.body) for (let reader = answer.body.getReader(), part; !(part = await reader.read()).done;) to({bytes: part.value});
      to({end: true});
    } catch (error) {
      if (!signal.aborted) to({why: error instanceof TypeError ? `${host}: the browser did not reach it, or the site does not let other pages read it (CORS)${agent ? ', or it leads elsewhere' : ''}` : error.message});
    }
  }
}

/** How a person is told of `host` at `port`: as an address has it, where the port of https goes unsaid. */
export const place = (host, port) => (host.includes(':') ? `[${host}]` : host) + (port === 443 ? '' : `:${port}`);
/** `host` as the browser reads it, so that what is checked is what is reached: 0x64.0x65.1.2 is 100.101.1.2. */
export function plain(host) {
  host = host.replace(/^\[|\]$/g, '');
  if (!/^([\da-f:.]*:[\da-f:.]*|[\w.-]+)$/i.test(host)) throw new Error('not the name of a host: ' + host);
  const read = new URL(`https://${host.includes(':') ? `[${host}]` : host}`).hostname.replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (/^$|\.\.|\.$/.test(read)) throw new Error('not the name of a host: ' + host);
  const [, high, low] = /^::ffff:([\da-f]+):([\da-f]+)$/.exec(read) ?? [];
  return high ? [high, low].flatMap(part => [parseInt(part, 16) >> 8, parseInt(part, 16) & 255]).join('.') : read;
}

/** The body whose chunks `bytes` holds, or null while some are to come. */
function unchunked(bytes) {
  const parts = [];
  for (let at = 0; ;) {
    const end = bytes.indexOf(10, at);
    if (end < 0) return null;
    const [digits] = /^[0-9a-f]{1,8}(?=[;\s])/i.exec(decoder.decode(bytes.subarray(at, end + 1))) ?? [], size = parseInt(digits, 16);
    if (!digits) throw new Error('a chunk with no size');
    if (size === 0) return joined(parts);
    if (bytes.length < end + 1 + size + 2) return null;
    parts.push(bytes.subarray(end + 1, end + 1 + size));
    at = end + 1 + size + 2;
  }
}
