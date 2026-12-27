// The page's part of a program's system calls: it starts programs, joins their streams to the tailnet, to the browser's
// own fetch or to one another, and keeps their files.
import {quoted} from './agent.js';
import {LINK, from64, to64} from './bytes.js';
import {netted} from './net.js';
import {windowed} from './windows.js';
import {Incoming, lines} from './worker_http.mjs';
import * as Measure from './measure.js';
const encoder = new TextEncoder(), decoder = new TextDecoder();
/** The companies whose models `cosmic agent` asks (cmd/cosmic/tabos/ways.tl): where they are, and the variable of a program that holds
 *  a word in place of the key. */
const MODELS = {ANTHROPIC_API_KEY: 'api.anthropic.com', OPENAI_API_KEY: 'api.openai.com', GEMINI_API_KEY: 'generativelanguage.googleapis.com',
  OPENROUTER_API_KEY: 'openrouter.ai'};
// What a browser sets itself, or takes for a reason to ask the other site first.
const OWN_HEADERS = /^(host|connection|content-length|transfer-encoding|accept-encoding|user-agent|expect|te|keep-alive|upgrade|origin|referer|cookie|sec-.*|proxy-.*)$/;
// Those that `Ways.send` (cmd/cosmic/tabos/ways.tl) refuses, changes or leaves out.
const KEY_HEADERS = /^(authorization|x-api-key|x-goog-api-key|x-github-api-version)$/;
/** The socket at which an agent finds the desktop, and the file that tells it so, beside the person's own servers; and the socket at which
 *  `cosmic tailscale` finds the tab's node, tailscaled's own. */
const MEETS_MS = 30_000, DESKTOP = '/run/desktop.sock', JUDGE = '/run/judge.sock', TAILSCALED = '/var/run/tailscale/tailscaled.sock', SERVERS = '/run/servers.json', HERE = '/home/tab/', HOME = '/root/';
/** What a build left is kept up to this many bytes. */
const BUILT_MOST = 1 << 30;
/** What goes on from the builds before it. The others do not wait for what is on the disk. */
const BUILDING = /^(build|cache|check|compile|docs|fix|lsp|pack|profile|sql|test|todos|uses)$|\.tl$/;
const REQUEST_MOST = 32 << 20, SEND_MOST = 1 << 20;

/** Whether `host` is where a company's models are, which an agent itself reaches and what it starts does not. */
export const models = host => Object.values(MODELS).includes(host);

/** The file of the tab's own cosmic, for the programs. */
export const COSMIC = '/cosmic.db';
/** Where the version of a file that the person had is kept, once an agent changes it. */
export const before = path => '.old/' + path;

/** What a program started. `asked` notes that it asked for a key itself, and `stop` ends it. */
class Run {
  /** `said(fd, bytes)` takes what it prints. */
  constructor(said) { Object.assign(this, {said, program: null, early: [], over: false, asked: false, stop: () => {}}); }
  /** Takes the program that does the work, where it is one: it has the input from here on. */
  begun(program) {
    this.program = program; this.stop = () => program.kill();
    if (this.over) return program.kill();
    for (const bytes of this.early.splice(0)) program.input(bytes);
  }
  input(bytes) { if (this.program) this.program.input(bytes); else this.early.push(bytes); }
  end() { this.over = true; this.stop(); }
}

/** What the person's builds left, on the disk: a worker of its own (built.js) reads and writes it. */
class Built {
  constructor(pool, secret) { Object.assign(this, {store: {pool, secret}, heard: []}); }
  /** What the worker answers to `message`. It starts with the first, as most who open the page build nothing. */
  ask(message) {
    if (!this.worker) {
      this.worker = new Worker(new URL('built.js', import.meta.url), {type: 'module'});
      this.worker.onmessage = ({data}) => { const [done, fail] = this.heard.shift(); if (data.error) fail(new Error(data.error)); else done(data.files); };
      this.worker.onerror = () => { for (const [, fail] of this.heard.splice(0)) fail(new Error('its worker ended')); };
      this.ask(this.store).catch(() => {});
    }
    return new Promise((done, fail) => { this.heard.push([done, fail]); this.worker.postMessage(message); });
  }
  /** Keeps `files`, or what a later build leaves while others are written. */
  async write(files) {
    this.next = files;
    if (this.writing) return;
    this.writing = true;
    try { while (this.next) { const now = this.next; this.next = null; await this.ask({files: now}); } } catch (error) { console.error(`what the build left is not kept: ${error.message}`); } finally { this.writing = false; }
  }
  end() { this.worker?.terminate(); }
}

export class Kernel {
  /** `cosmic(what, more)` asks the tab's own program, and `command` is the command line (parts.js). */
  constructor(cosmic, command) { Object.assign(this, {cosmic, command, conns: new Map(), routes: new Map(), live: new Set(), windows: [], files: new Map(), saving: Promise.resolve()}); }

  /** What a connection of the tailnet has to say. */
  conn({conn, body, why}) {
    const take = this.conns.get(conn);
    if (body == null) this.conns.delete(conn);
    take?.(body == null ? null : from64(body), why);
  }

  /** Ends every connection: the tab's node is gone. */
  cut() { for (const take of this.conns.values()) take(null, 'the tab left the tailnet'); this.conns.clear(); }

  /** The tab's files, each with its path, a Blob, its mode, when it changed and its number. Each Blob is taken once for each time that it was written. */
  home() {
    return this.next(async () => {
      const {files} = await this.cosmic('files');
      this.files = new Map(await Promise.all(files.map(async ({path, at, size, mode, ino}) => {
        const was = this.files.get(path);
        return [path, {at, mode, ino, blob: was?.at === at && was.blob.size === size ? was.blob : (await this.cosmic('read', {path, raw: true})).blob}];
      })));
      return [...this.files].map(([path, {blob, mode, at, ino}]) => [path, blob, mode, at, ino]);
    });
  }
  /** Does `work` once all that was written before is kept, and before what comes after. */
  next(work) {
    const done = this.saving.then(work);
    this.saving = done.catch(() => {}); return done;
  }
  /** Writes `path`, for `from` or for the person. */
  write(path, bytes, from) { return this.change([[path, new Blob([bytes])]], [], from); }
  remove(path, from) { return this.change([], [path], from); }
  /** Writes the files `put`, each a path, a Blob and maybe a mode, when it changed and its number, and removes those of `gone`, or fails with why one is refused. */
  async change(put, gone, from) {
    const saved = await this.next(() => this.keep(put, gone, from));
    if (saved.lost.length) throw new Error(saved.lost[0].why);
    return saved;
  }
  /** The tab's own program keeps the files, and the versions from before an agent's change (cmd/cosmic/tabos/home.tl). */
  async keep(put, gone, from, raw = false) {
    const give = {}, files = put.map(([path, blob, mode, at, ino], i) => { const file = `/tmp/save.${i}`; give[file] = blob; return {path, file, mode, at, ino}; });
    const saved = await this.cosmic('save', {put: files, gone, agent: !!from?.inside, raw, give});
    await this.told(saved.changed, from, new Map([...put, ...gone.map(path => [path])].map(one => [one[0], one])), saved.at);
    // Where a link led elsewhere, those that show the file by the name of the link hear of it too.
    if (!raw && saved.changed.length) for (const [path] of put) if (!saved.changed.includes(path)) this.changed?.(path, from);
    return saved;
  }
  /** Gives the files `paths`, which changed, to every running program but `from`, which wrote those that `known` has. */
  async told(paths, from, known = new Map(), at) {
    const heard = [...this.live].some(program => program !== from || paths.some(path => !known.has(path)));
    const changes = await Promise.all(paths.map(async path => {
      const [, blob = null, ...more] = known.get(path) ?? [];
      if (known.has(path) || !heard) return [path, blob, ...more];
      // It is kept, whether or not it can be read now: a program then has what it had.
      try { const file = await this.held(path, true); return [path, file?.blob ?? null, file?.mode ?? null, file?.at, file?.ino]; } catch (error) { console.error(error); return [path]; }
    }));
    for (const [path, blob, , when = at] of changes) if (known.has(path) && blob) this.files.set(path, {at: when, blob}); else this.files.delete(path);
    for (const program of this.live) { const news = changes.filter(([path, blob]) => blob !== undefined && (program !== from || !known.has(path))); if (news.length) program.tell(news); }
    for (const [path] of changes) this.changed?.(path, from);
  }
  /** The bytes of `path`, or null where there is no such file. */
  async bytes(path) { const file = await this.held(path); return file && new Uint8Array(await file.blob.arrayBuffer()); }
  /** The Blob of the file that `path` leads to, or with `raw` of a link itself, its mode, its type, when it changed and its number, or null. */
  async held(path, raw = false) {
    const read = () => this.cosmic('read', {path, raw});
    try { return await read(); } catch {
      if (!(await this.cosmic('files')).files.some(file => file.path === path && (raw || file.mode !== LINK))) return null;
      // A program may have made it since: only a second refusal is one.
      return read();
    }
  }
  /** Writes `path` as a page that an agent drew: the files of the person's that this changed, by the names that `undo` takes. */
  async drawn(path, bytes) { return (await this.write(path, bytes, {inside: true})).theirs; }
  /** Gives `path` and the version from before each other's place: whether `path` is now what an agent wrote, or null where the
   *  agent had removed it, and it is back. */
  undo(path) { return this.next(async () => { const {changed, agent = null} = await this.cosmic('undo', {path}); await this.told(changed); return agent; }); }
  /** Keeps what the program `from` wrote and removed. */
  save(put, gone, say, from) {
    return this.next(async () => {
      let saved;
      try { saved = await this.keep(put, gone, from, true); } catch (error) { saved = {theirs: [], lost: [...put.map(([path]) => path), ...gone].map(path => ({path, why: error.message}))}; }
      for (const path of [...put.map(([path]) => path), ...gone]) from.lost.delete(path);
      for (const {path, why} of saved.lost) { from.lost.add(path); say(`${path} was not ${gone.includes(path) ? 'removed' : 'kept'}: ${why}\n`); }
      const {theirs} = saved;
      if (theirs.length) { say(`what was there before stays in ${theirs.slice(0, 5).map(before).join(' ')}${theirs.length > 5 ? ` and ${theirs.length - 5} more` : ''}\n`); from.agent?.changed(theirs); }
    });
  }

  /** Has what the person's builds leave kept on the disk, in the store `pool`, whose key is `secret`; or with none, no more. */
  keeps(pool, secret) { this.disk?.end(); this.disk = pool ? new Built(pool, secret) : null; this.before = null; }
  /** What the person's builds left, those before the page loaded too: what is on the disk goes before what a program that did not wait
   *  for it left since, as a state is one whole. */
  async left() {
    await (this.before ??= this.disk?.ask({}).catch(error => { console.error(`what the last build left does not open: ${error.message}`); return []; }).then(was => { if (was.length) this.built = was; }));
    return this.built;
  }

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did.
   *  `exec(asked, run)` runs what a terminal's shell starts, and gives its status. `policies` are the texts of those that hold the program.
   *  `agent` is the agent (agent.js) whose program it is: the agent itself, or, with `inside`, one that the agent started.
   *  One that a program starts by itself has no `agent`, and is `guarded`, as what it starts is: no one is asked for it.
   *  `opens()` hears of each stream that it opens and of what it writes to files, before that is done.
   *  `typed`: the shell of a terminal starts it, for the person.
   *  `terminal`: its input is what is typed, which a program reads a line at a time.
   *  `paints(id)` hears that it has painted a canvas of its window for the first time.
   *  `draws`: the columns and rows of the terminal that shows what it prints, which draws pictures.
   *  `called`: what it is named where the desktop measures itself. */
  start(words, {out, paints, serve, opens, exec, policies = [], env: own = {}, agent = null, inside = false, guarded = false, typed = false, draws, terminal = false, hides, called = words[0] ?? 'repl'}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], closers = new Map();
    let exits = false;
    let finish, live = false, over = false, printed = 0;
    const began = performance.now(), took = {};
    const missed = [], runs = new Map();
    const program = {words, window: own.WINDOWID, shell: !!serve, lost: new Set(), agent, inside, guarded: guarded || !!agent || (words.find((word, i) => !word.startsWith('-') && words[i - 1] !== '--database') === 'agent'), tell: changes => { if (live) worker.postMessage({changes}); else missed.push(changes); },
      done: new Promise(done => { finish = done; }),
      input: bytes => program.give({input: bytes}), give: (message, moved) => { if (live) worker.postMessage(message, moved); else waiting.push([message, moved]); },
      // Ctrl-D: what is read ends once, for whichever program reads.
      mark: () => program.give({mark: true}),
      end: () => program.input(new Uint8Array()),
      kill: (status = 130) => {
        if (over) return;
        over = true; this.live.delete(program);
        worker.terminate(); this.command.stop(worker);
        for (const close of closers.values()) close(!exits);
        for (const run of runs.values()) run.end();
        Measure.event('program', called, performance.now() - began, {...took, status, printed, ok: status === 0 || status === 130, by: agent || guarded ? 'agent' : typed ? 'person' : 'page'});
        finish(status);
      },
    };
    // What a build left goes to the next one: the person's to the person's, and each agent's to its own, as it is code that the next runs.
    // Of two at once, the one that ends last has its say, and what the other made is made again.
    const keeper = agent ?? (program.guarded ? null : this);
    // What it starts by itself, as an agent does its worker: held as it is.
    exec ??= ({args: [, ...list], env: {TERM_PROGRAM, COSMIC_WINDOW, ...env}, terminal: [types, shows], policies}, run) => {
      const child = this.start(list, {agent, inside: program.guarded, guarded: program.guarded, env: {...env, ...(shows && draws ? {} : {TERM: 'dumb'})}, draws: shows ? draws : undefined, terminal: terminal && types, hides: types ? hides : undefined, policies, out: (bytes, fd) => run.said(fd, bytes)});
      run.begun(child);
      return child.done;
    };
    this.live.add(program);
    const say = text => out(encoder.encode(text), 2);
    const writers = new Map();
    worker.onerror = event => { say(`the program did not start: ${event.message ?? 'no worker'}\n`); program.took = 0; program.kill(134); };
    worker.onmessage = ({data}) => {
      if (over) return;
      if (data.out) { took.first ??= performance.now() - began; printed += data.out.length; return void out(data.out, data.fd); }
      if (data.measured) return Measure.from(called, data.measured);
      if (data.painted) return void paints?.(data.painted);
      if (data.put) opens?.();
      if (data.put) return void this.save(data.put, data.gone, say, program);
      if (data.built && keeper) keeper.built = data.built.reduce((sum, [, blob]) => sum + (blob?.size ?? 0), 0) > BUILT_MOST ? null : data.built;
      // What was kept is read before it is written over.
      if (data.built && keeper === this && this.before) this.left().then(built => this.disk?.write(built ?? []));
      // A program whose file was refused did not do what it says it did.
      if ('exit' in data) return void this.saving.then(() => { exits = true; program.took = data.read; took.memory = data.memory; program.kill(data.exit || (program.lost.size ? 5 : 0)); });
      if (data.start) {
        const from = data.start, tell = message => { if (!over) worker.postMessage({from, ...message}); }, run = new Run((fd, bytes) => tell({fd, bytes}));
        runs.set(from, run);
        // How much it read of its input, which one that was stopped does not say. Nor does one that asked for a key, as what was
        // typed before the question goes to nothing else.
        return void exec(data, run).then(status => { runs.delete(from); tell({over: status, read: run.program ? run.program.took : run.asked ? undefined : 0}); });
      }
      if (data.to) { const run = runs.get(data.to); return data.kill ? void run?.end() : void run?.input(data.input); }
      if (data.write) return void writers.get(data.write)?.(data.bytes);
      if (data.close) { closers.get(data.close)?.(); closers.delete(data.close); writers.delete(data.close); return; }
      const id = data.open, to = message => { if (!over) worker.postMessage({stream: id, ...message}); };
      const fail = why => to({why}), url = String(data.url), [kind] = url.split(':', 1), rest = url.slice(kind.length + 1);
      const on = (write, close) => { writers.set(id, write); closers.set(id, close); };
      opens?.();
      if (serve?.(kind, rest, to, on)) return;
      // What is typed at the terminal is not shown while this is open (internal/cosmic/unseen.tl).
      if (kind === 'hidden' && hides) { hides(true); on(() => {}, () => hides(false)); return to({opened: true}); }
      if (['tcp', 'tls', 'ws', 'wss'].includes(kind)) this.connect(kind, rest, program, to, on, data).catch(error => fail(error.message));
      else if ((kind === 'window' || kind === 'net' || (kind === 'unix' && rest === DESKTOP)) && (agent || !program.guarded)) {
        // A program of the person's does there what an agent may.
        if (kind === 'window') windowed(rest, this.hand_of(program), this.cosmic, to, on, say, agent); else if (kind === 'net') netted(rest, this.hand_of(program), this, program, to, on); else this.desktop(this.hand_of(program), to, on);
      }
      // The agent itself, which holds the talk with the person: nothing that it started answers for it.
      else if (kind === 'unix' && rest === JUDGE && agent?.by_person && !inside) agent.judge(to, on);
      else if (kind === 'unix' && rest === TAILSCALED) this.tailscaled(to, on);
      else fail(kind === 'unix' ? 'this tab has no such service' : 'nothing answers here');
    };
    Promise.all([this.home(), this.cosmic('env'), this.command.ready(), this.meets()]).then(async ([files, {env: held, word}]) => {
      if (over) return;
      const env = {TERM: 'dumb', HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', LANG: 'C.UTF-8', TZ: Intl.DateTimeFormat().resolvedOptions().timeZone ?? 'UTC', COSMIC_BUILD_CACHE: '0', COSMIC_BUILD_HOME: '/tmp/cosmic', ...held, ...own, ...(draws ? {TERM_PROGRAM: 'cosmic', COLUMNS: String(draws.columns), LINES: String(draws.rows)} : {})};
      // A shell that began before a sign-out has the word yet. And the agent's own way to push speaks git's protocol, which github.com lets no page do:
      // the git of its terminal pushes.
      if (env.GITHUB_TOKEN === word && (!held.GITHUB_TOKEN || (program.guarded && !inside))) delete env.GITHUB_TOKEN;
      const given = {}, mine = words.some(word => /^--mcp(=|$)/.test(word));
      if (agent && !inside && mine) say('the servers are those of --mcp alone, so the agent does not see the desktop\n');
      if (agent && !inside && !mine) {
        const config = (env.XDG_CONFIG_HOME || env.HOME + '/.config') + '/cosmic/mcp.json', name = config.startsWith(HERE) ? config.slice(HERE.length) : config.startsWith(HOME) ? '.root/' + config.slice(HOME.length) : '';
        const found = files.some(([path]) => path === name) && await this.held(name);
        let own = {};
        if (found) try { own = JSON.parse(await found.blob.text()); if (own?.constructor !== Object) throw new Error('it is no object'); } catch (error) { say(`${config} is left out: ${error.message}\n`); }
        given[SERVERS] = encoder.encode(JSON.stringify({...own, servers: {...own.servers, desktop: {socket: DESKTOP, description: await agent.about()}}}));
        words = [...words.slice(0, 2), '--mcp', SERVERS, ...words.slice(2)];
      }
      const built = [...(keeper === this && BUILDING.test(words[0]) ? await this.left() : keeper?.built) ?? []];
      // What an agent starts asks no model.
      if (inside) for (const name of Object.keys(MODELS)) delete env[name]; else if (agent?.by_person) env.COSMIC_AGENT_JUDGE = JUDGE;
      await this.command.start(worker, {args: ['cosmic', ...words], env, files, built, given, terminal, policies, windows: this.windows, machines: this.machines});
      if (over) return this.command.stop(worker);
      live = true; took.started = performance.now() - began;
      for (const changes of missed) worker.postMessage({changes});
      for (const one of waiting) worker.postMessage(...one);
    }).catch(error => { say(`cosmic did not start: ${error.message}\n`); program.kill(134); });
    return program;
  }

  /** Has each program know the machines of the tailnet by their names, or null where the tab is on none, and looks again while it is on one. A machine
   *  whose name another has too, or that has only digits for one, goes by its address, as a name that passes to another would mislead. */
  async meets() {
    clearTimeout(this.meeting);
    const {joined, machines} = await this.cosmic('machines'), now = new Map(), alone = name => machines.filter(one => one.name === name).length === 1;
    if (joined) for (const {name, address} of machines) if (address) now.set(/^[\w-][\w.-]*$/.test(name) && !/^[\d.]+$/.test(name) && alone(name) ? name : address, address);
    if (joined) this.meeting = setTimeout(() => this.meets().catch(() => {}), MEETS_MS);
    this.peers = now;
    const names = joined ? [...now.keys()] : null;
    if (JSON.stringify(names) === JSON.stringify(this.machines)) return;
    this.machines = names; for (const program of this.live) program.give({machines: names});
  }
  /** Tells the programs which windows there are: the id of each, and the names of its files. */
  shows(windows) { if (JSON.stringify(windows) === JSON.stringify(this.windows)) return; this.windows = windows; for (const program of this.live) program.give({windows}); }

  /** Which way leads to `host`, a plain one: 'node' or 'browser'. The tab's own program knows (cmd/cosmic/tabos/ways.tl). */
  async route(host, agent = false) {
    // Those that ask the same before the answer came share it.
    const asked = JSON.stringify([host, agent]);
    if (!this.routes.has(asked)) this.routes.set(asked, this.cosmic('way', {host, agent}).finally(() => this.routes.delete(asked)));
    return (await this.routes.get(asked)).way;
  }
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

  /** What asks the person for `program`: its agent, or a hand of its own, where the person or a program of theirs started it. */
  hand_of(program) {
    if (program.agent || program.hand) return program.agent ?? program.hand;
    const hand = program.hand = this.hand(); hand.within = program.window; hand.from = program.shell ? 'a line in a terminal' : `a program, ${quoted(`cosmic ${program.words.join(' ')}`, 100)}`;
    program.done.then(() => hand.end());
    return hand;
  }
  /** Opens a program's connection. This is the one place where the network is guarded, and it is the same for every program, whoever started it: the
   *  person says yes to a host before anything goes there, as it could be told what the program read, and a machine of the tailnet takes it for the
   *  person. `cosmic agent` alone reaches the companies of its models unasked. One that is `held` to it, by a policy of its own, is led to no other
   *  host, and to a machine of the tailnet only where it is `named`. A WebSocket is always the browser's. */
  async connect(kind, rest, program, to, on, {held = false, named = true, to: to_host} = {}) {
    const early = [], {inside} = program, gone = new AbortController();
    let write = bytes => early.push(bytes), close = () => { close = null; gone.abort(); };
    on(bytes => write(bytes), () => close?.());
    const socket = kind === 'ws' || kind === 'wss' ? new URL(`${kind}:${rest}`) : null, tls = kind === 'tls' || kind === 'wss';
    const at = socket ? `${socket.hostname}:${socket.port || (tls ? 443 : 80)}` : rest, cut = at.lastIndexOf(':'), host = plain(at.slice(0, cut)), port = Number(at.slice(cut + 1));
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('not a port: ' + rest);
    if (kind === 'ws' && !/^(127\.0\.0\.1|localhost)$/.test(host)) throw new Error(`${host}: the browser opens a WebSocket that is not encrypted to this computer alone: use wss`);
    // Asked before the name is looked up, which may tell the name to others.
    if (!(program.guarded && kind === 'tls' && !inside && port === 443 && models(host))) {
      const by = this.hand_of(program);
      // A name may pass to another machine, so a yes is for the address that it has now.
      await by.reach(to_host ?? host, port, tls, {signal: gone.signal, ...(to_host ? {text: `Let ${by.from ?? 'the agent'} connect to ${host}:${port}, which is ${to_host}?`} : {})});
    }
    const way = await this.route(to_host ?? host, program.guarded);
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
    } else if (tls && way === 'browser') this.browser({host, port, agent: program.guarded || held, keyed: program.guarded && !inside, inside, leads: held ? null : signal => this.hand_of(program).reach(host, port, tls, {signal, leads: true})}, to, then); else this.tcp({host: to_host ?? host, port, agent: program.guarded}, to, then, tls);
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** One request to the tab's node, as tailscaled takes it at its socket, and the answer. */
  tailscaled(to, on) {
    const text = new TextDecoder();
    let request = '';
    on(bytes => {
      if (request === null) return;
      request += text.decode(bytes, {stream: true});
      if (!request.includes('\r\n\r\n')) return;
      this.cosmic('localapi', {request}).then(({reply}) => { to({bytes: encoder.encode(reply)}); to({end: true}); }, error => to({why: error.message}));
      request = null;
    }, () => {});
    to({opened: true});
  }

  /** Has `to` hear the connection `conn` of the tab's own program. That says nothing of it before the answer that gives its number. */
  heard(conn, to) { this.conns.set(conn, (bytes, why) => to(bytes ? {bytes} : why ? {why} : {end: true})); }
  /** Sends `bytes` on the connection `conn`. */
  async sends(conn, bytes) { for (let at = 0; at < bytes.length; at += SEND_MOST) await this.cosmic('send', {conn, body: to64(bytes.subarray(at, at + SEND_MOST))}); }
  /** Ends the connection `conn`. */
  ends(conn) { this.conns.delete(conn); this.cosmic('send', {conn}).catch(() => {}); }
  /** A connection by the tab's node, to a machine of the tailnet, or through the WireGuard tunnel or the exit node, which speaks TLS there where `tls` is set. */
  tcp(site, to, on, tls = false) {
    const called = Measure.timed('connect', 'node', () => this.cosmic('dial', {...site, tls})), fail = error => to({why: error.message});
    let closed = false, turn = called;
    on(bytes => { turn = turn.then(async () => this.sends((await called).conn, bytes)); turn.catch(fail); }, () => {
      closed = true;
      // It is heard no more at once, and ends once what was written is on its way.
      called.then(({conn}) => { this.conns.delete(conn); const ends = () => this.ends(conn); turn.then(ends, ends); }, () => {});
    });
    called.then(({conn}) => { if (closed) return; this.heard(conn, to); to({opened: true}); }, fail);
  }

  /** An https request, in the words of HTTP/1.1, which the browser makes: one for each stream. */
  async browser(site, to, on) {
    const came = new Incoming(), stop = new AbortController();
    let size = 0;
    on(bytes => {
      if (size > REQUEST_MOST) return;
      size += bytes.length; came.push(bytes);
      if (size > REQUEST_MOST) { stop.abort(); to({why: 'a request of more than 32 MB'}); }
    }, () => stop.abort());
    to({opened: true});
    try {
      const head = await came.head(), body = await came.whole(head), [method, path] = head.first.split(' ');
      if (!stop.signal.aborted) await this.fetched(site, {method, path, headers: [...head.headers]}, body, to, stop.signal);
    } catch (error) { if (!stop.signal.aborted) to({why: error.message}); }
  }
  async fetched({host, port, agent, keyed, inside, leads}, {method, path, headers}, body, to, signal) {
    const began = performance.now(), took = {sent: body?.length, got: 0, ok: false};
    try {
      // A path that does not begin as one would go on with the host's name.
      if (!path?.startsWith('/')) throw new Error('not a path: ' + path);
      const url = new URL(`https://${host.includes(':') ? `[${host}]` : host}:${port}${path}`), kept = new Headers();
      const own = headers.filter(([name]) => !OWN_HEADERS.test(name));
      // The tab's own program puts a key in, where the program holds the word for one and may send it there. A request with none of the
      // headers that it looks at goes as it is: a clone sends thousands.
      const {headers: sent, secret, follows} = !own.some(([name]) => KEY_HEADERS.test(name)) ? {headers: own, secret: false} : await this.cosmic('request', {origin: url.origin, path: url.pathname, keyed, inside, headers: own});
      for (const [name, value] of sent) kept.append(name, value);
      const asks = redirect => fetch(url, {method, headers: kept, body: method === 'GET' || method === 'HEAD' ? undefined : body, signal, credentials: 'omit', referrerPolicy: 'no-referrer', redirect});
      let answer = await asks(follows && leads ? 'follow' : 'manual');
      // The site leads elsewhere, and the browser does not say where: that is new access too.
      if (answer.type === 'opaqueredirect') {
        if (secret || !leads || !/^(GET|HEAD)$/.test(method)) throw new Error(`${host} leads this request elsewhere, and the browser does not say where: name the address that it leads to`);
        await leads(signal); answer = await asks('follow');
      }
      took.first = performance.now() - began; took.status = answer.status;
      // The browser undid what the body was packed with.
      to({bytes: encoder.encode(`HTTP/1.1 ${answer.status} ${answer.statusText || 'OK'}\r\nconnection: close\r\n${lines([...answer.headers].filter(([name]) => name !== 'content-encoding'))}\r\n`)});
      if (answer.body) for (let reader = answer.body.getReader(), part; !(part = await reader.read()).done;) { took.got += part.value.length; to({bytes: part.value}); }
      took.ok = answer.ok; to({end: true});
    } catch (error) {
      if (!signal.aborted) to({why: error instanceof TypeError ? `${host}: the browser did not reach it, or the site does not let other pages read it (CORS)` : error.message});
    } finally { Measure.event('request', models(host) ? host : 'a site', performance.now() - began, {...took, app: agent?.page?.file, ok: took.ok || signal.aborted, stopped: signal.aborted}); }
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
