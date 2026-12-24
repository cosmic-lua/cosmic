// The page's part of a program's system calls: it starts programs, joins their streams to the tailnet, to the browser's
// own fetch or to one another, and keeps their files.
import {kept_from_agents} from './agent.js';
const encoder = new TextEncoder(), decoder = new TextDecoder();
export const from64 = text => Uint8Array.fromBase64?.(text) ?? Uint8Array.from(atob(text), c => c.charCodeAt(0));
export function to64(bytes) {
  if (bytes.toBase64) return bytes.toBase64();
  let text = '';
  for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
  return btoa(text);
}
/** The companies whose models `cosmic agent` asks. A program holds `kept` in place of a key, in the variable `env`; only this
 *  page puts the key in, in a request to `origin` for one of `paths` alone, with the `headers` that a browser must send. */
export const MODELS = {
  anthropic: {name: 'Anthropic', env: 'ANTHROPIC_API_KEY', kept: 'sk-ant-kept-by-this-tab', key: /^sk-ant-[\w-]{10,500}$/, begins: 'sk-ant-…', keys: 'https://platform.claude.com/settings/keys',
    origin: 'https://api.anthropic.com', paths: /^\/v1\/(messages|models)$/, headers: {'anthropic-dangerous-direct-browser-access': 'true'}},
  openai: {name: 'OpenAI', env: 'OPENAI_API_KEY', kept: 'sk-kept-by-this-tab', key: /^sk-(?!ant-|or-)[\w-]{10,500}$/, begins: 'sk-…', keys: 'https://platform.openai.com/api-keys',
    origin: 'https://api.openai.com', paths: /^\/v1\/(responses|chat\/completions|models)$/},
  openrouter: {name: 'OpenRouter', env: 'OPENROUTER_API_KEY', kept: 'sk-or-v1-kept-by-this-tab', key: /^sk-or-[\w-]{10,200}$/, begins: 'sk-or-…', keys: 'https://openrouter.ai/keys',
    origin: 'https://openrouter.ai', paths: /^\/api\/v1\/(chat\/completions|responses|messages|models|generation)(\/|$)/},
};
/** What `git` holds in place of the GitHub token. The page puts the token in for api.github.com alone, where the shell of a
 *  terminal started `git`: one that a program or an agent starts reads public repositories, and pushes nothing. */
const KEPT_TOKEN = 'github-token-kept-by-this-tab';
const TOKEN_FOR = [['GET', /^\/repos\/[\w.-]+\/[\w.-]+(\/(git|commits|pulls)(\/|$)|$)/], ['POST', /^\/repos\/[\w.-]+\/[\w.-]+\/(git\/(blobs|trees|commits|refs)|pulls)$/], ['PATCH', /^\/repos\/[\w.-]+\/[\w.-]+\/git\/refs\/heads\/./]];
// What a browser sets itself, or takes for a reason to ask the other site first.
const OWN_HEADERS = /^(host|connection|content-length|transfer-encoding|accept-encoding|user-agent|expect|te|keep-alive|upgrade|origin|referer|cookie|sec-.*|proxy-.*)$/;
/** The socket at which an agent finds the desktop, and the file that tells it so, beside the person's own servers. */
const DESKTOP = '/run/desktop.sock', SERVERS = '/run/servers.json', HERE = '/home/tab/', HOME = '/root/';
const ABOUT = 'the desktop that the person sees, in which this session runs: its windows as data, and how to open, arrange, draw in and close them. Use it for anything about windows, the screen or the desktop';
const REQUEST_MOST = 32 << 20, FILE_MOST = 24 << 20, SEND_MOST = 1 << 20;

/** Whether `host` is where a company's models are, which an agent itself reaches and what it starts does not. */
export const models = host => Object.values(MODELS).some(({origin}) => new URL(origin).hostname === host);

const joined = parts => {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
};

export class Kernel {
  /** `cosmic(what, more)` asks the tab's own program, and `command` is the command line (parts.js). */
  constructor(cosmic, command) { Object.assign(this, {cosmic, command, suffix: '', conns: new Map(), early: [], dialing: 0, live: new Set(), files: new Map(), saving: Promise.resolve(), made: new Set(), touched: new Set()}); }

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
    const {files} = await this.cosmic('files'), now = new Map();
    for (const {path, at, size} of files) {
      const was = this.files.get(path);
      now.set(path, was?.at === at && was.bytes.length === size ? was : {at, bytes: from64((await this.cosmic('read', {path})).body)});
    }
    this.files = now;
    return [...now].map(([path, {bytes}]) => [path, bytes]);
  }
  /** Writes a file, and gives it to every running program but `from`, which wrote it. */
  async write(path, bytes, from) {
    if (bytes.length > FILE_MOST) throw new Error('a file here holds 24 MB at most');
    // What the person changes is theirs again.
    if (from?.inside) this.touched.add(path); else { this.made.delete(path); this.touched.delete(path); }
    await this.cosmic('write', {path, body: to64(bytes)});
    for (const program of this.live) if (program !== from) program.tell([[path, bytes]]);
  }
  async remove(path, from) {
    await this.cosmic('remove', {path});
    for (const program of this.live) if (program !== from) program.tell([[path, null]]);
  }
  save(put, gone, say, from) {
    this.saving = this.saving.then(async () => {
      let whole = true;
      for (const [path, bytes] of put) await this.write(path, bytes, from).then(() => from.lost.delete(path), error => { whole = false; from.lost.add(path); say(`${path} was not kept: ${error.message}\n`); });
      // A file moved to a name that is refused stays where it was.
      for (const path of gone) from.lost.delete(path);
      if (whole) for (const path of gone) await this.remove(path, from).catch(() => {});
    });
  }

  /** Keeps what a program of an agent changed: the files that agents made since the page was loaded, freely, and another
   *  where the person says yes. A git repository that holds a file of the person's is one thing, `NAME/.git`: any new
   *  file there may say where the person's next push goes. */
  async theirs(put, gone, say, from) {
    const names = [...put.map(([name]) => name), ...gone], not = new Set(names.filter(kept_from_agents)), told = [...not].filter(name => !name.startsWith('.cache/'));
    if (told.length) say(`not kept, as an agent's programs change no name that begins with a dot: ${told.slice(0, 5).join(' ')}\n`);
    const list = async () => { await this.saving; return new Map((await this.cosmic('files')).files.map(({path, at, size}) => [path, `${at} ${size}`])); };
    let here = await list();
    const others = new Map(), refuse = (which, why) => {
      if (which.length) say(`not kept, as ${why}: ${which.slice(0, 5).join(' ')}\n`);
      for (const name of which) { not.add(name); from.lost.add(name); }
      return which;
    };
    for (const name of names) if (!not.has(name)) {
      const [, base] = /^(.*?\/)\.git(\/|$)/.exec(name) ?? [];
      if (base && [...here.keys()].some(file => file.startsWith(base) && !this.made.has(file))) others.set(name, base + '.git');
      else if (here.has(name) && !this.made.has(name) && !name.endsWith('/')) others.set(name, name);
    }
    if (others.size) {
      const things = [...new Set(others.values())], kept = new Set(from.agent ? await from.agent.kept(things) : things), now = await list();
      const refused = refuse([...others.keys()].filter(name => kept.has(others.get(name))), 'the person did not let the agent change them');
      // Nor is what the person wrote or removed while they were asked.
      refused.push(...refuse(names.filter(name => !not.has(name) && here.get(name) !== now.get(name)), 'they changed meanwhile'));
      here = now;
      from.tell(await Promise.all(refused.map(async name => [name, here.has(name) ? await this.cosmic('read', {path: name}).then(({body}) => from64(body), () => null) : null])));
    }
    for (const name of names) if (!not.has(name) && !here.has(name)) this.made.add(name);
    this.save(put.filter(([name]) => !not.has(name)), gone.filter(name => !not.has(name)), say, from);
    return this.saving;
  }

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints, and `parent` the stream of a program that started it.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did.
   *  `agent` is the agent (agent.js) whose program it is: the agent itself, or, with `inside`, one that the agent started.
   *  One that a program starts by itself has no `agent`, and is `guarded`, as what it starts is: no one is asked for it.
   *  `typed`: the shell of a terminal starts it, for the person.
   *  `draws`: the columns and rows of the terminal that shows what it prints, which draws pictures. */
  start(words, {out, parent, serve, env: own = {}, agent = null, inside = false, guarded = false, typed = false, draws}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], children = new Map(), closers = new Map();
    let finish, live = false, over = false;
    const missed = [], git = typed && !agent && !inside && words[0] === 'git';
    const program = {git, token: false, lost: new Set(),
      words, shell: !!serve, agent, inside, guarded: guarded || !!agent || (words.find((word, i) => !word.startsWith('-') && words[i - 1] !== '--database') === 'agent'), tell: changes => { if (inside) changes = changes.filter(([name]) => !kept_from_agents(name)); if (live) worker.postMessage({changes}); else missed.push(...changes); },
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
        for (const {program: child} of children.values()) child.kill();
        finish(status);
      },
    };
    this.live.add(program);
    const say = text => out(encoder.encode(text), 2);
    const writers = new Map();
    worker.onerror = event => { say(`the program did not start: ${event.message ?? 'no worker'}\n`); program.kill(134); };
    // What an agent's program does after it changed a file waits until the file is kept, or refused.
    let turn = Promise.resolve();
    worker.onmessage = ({data}) => {
      if (!inside || (data.out && !serve)) return void heard(data);
      turn = turn.then(() => data.put ? this.theirs(data.put, data.gone, say, program) : heard(data)).catch(error => say(error.message + '\n'));
    };
    const heard = data => {
      if (over) return;
      if (data.out) return void out(data.out, data.fd);
      if (data.put) return void this.save(data.put, data.gone, say, program);
      // A program whose file was refused did not do what it says it did.
      if ('exit' in data) return void this.saving.then(() => program.kill(data.exit || (program.lost.size ? 5 : 0)));
      if (data.write) return void writers.get(data.write)?.(data.bytes);
      if (data.close) { closers.get(data.close)?.(); closers.delete(data.close); writers.delete(data.close); return; }
      const id = data.open, to = message => { if (!over) worker.postMessage({stream: id, ...message}); };
      const fail = why => to({why}), url = String(data.url), [kind] = url.split(':', 1), rest = url.slice(kind.length + 1);
      const on = (write, close) => { writers.set(id, write); closers.set(id, close); };
      if (serve?.(kind, rest, to, on)) return;
      if (kind === 'tcp' || kind === 'tls') this.connect(kind, rest, program, to, on).catch(error => fail(error.message));
      else if (kind === 'unix' && rest === DESKTOP && agent && !inside) this.desktop(agent, to, on);
      else if (kind === 'run') {
        const [number, list] = [rest.slice(0, rest.indexOf(':')), rest.slice(rest.indexOf(':') + 1)];
        const child = {early: [], print: null};
        child.program = this.start(JSON.parse(list), {parent: to, agent, inside: program.guarded, guarded: program.guarded, env: own, out: bytes => child.print ? child.print({bytes}) : child.early.push(bytes)});
        child.program.done.then(() => { to({end: true}); child.print?.({end: true}); });
        children.set(number, child);
        on(bytes => child.program.input(bytes), () => child.program.kill());
        to({opened: true});
      } else if (kind === 'out' && children.has(rest)) {
        const child = children.get(rest);
        child.print = to; to({opened: true});
        for (const bytes of child.early.splice(0)) to({bytes});
        on(() => {}, () => { child.print = () => {}; });
      } else if (kind === 'page' && parent) { on(bytes => parent({bytes}), () => {}); to({opened: true}); }
      else fail(kind === 'unix' ? 'this tab has no such service; `cosmic tailscale status` asks its own node' : 'nothing answers here');
    };
    Promise.all([this.home(), this.cosmic('hello'), git ? this.cosmic('secret', {name: 'github'}) : {}, this.command.ready()]).then(async ([files, {models}, {value: token}]) => {
      if (over) return;
      program.token = !!token;
      const env = {TERM: 'dumb', HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', LANG: 'C.UTF-8', COSMIC_BUILD_CACHE: '0', ...Object.fromEntries(models.map(id => [MODELS[id].env, MODELS[id].kept])), ...(token ? {GITHUB_TOKEN: KEPT_TOKEN} : {}), ...own, ...(draws ? {TERM_PROGRAM: 'cosmic', COLUMNS: String(draws.columns), LINES: String(draws.rows)} : {})};
      const given = {}, mine = words.some(word => /^--mcp(=|$)/.test(word));
      if (agent && !inside && mine) say('the servers are those of --mcp alone, so the agent does not see the desktop\n');
      if (agent && !inside && !mine) {
        const config = (env.XDG_CONFIG_HOME || env.HOME + '/.config') + '/cosmic/mcp.json', name = config.startsWith(HERE) ? config.slice(HERE.length) : config.startsWith(HOME) ? '.root/' + config.slice(HOME.length) : '';
        const found = files.find(([path]) => path === name);
        let own = {};
        if (found) try { own = JSON.parse(decoder.decode(found[1])); if (own?.constructor !== Object) throw new Error('it is no object'); } catch (error) { say(`${config} is left out: ${error.message}\n`); }
        given[SERVERS] = encoder.encode(JSON.stringify({...own, servers: {...own.servers, desktop: {socket: DESKTOP, description: ABOUT}}}));
        words = [...words.slice(0, 2), '--mcp', SERVERS, ...words.slice(2)];
      }
      // What an agent starts asks no model.
      if (inside) for (const {env: name} of Object.values(MODELS)) delete env[name];
      await this.command.start(worker, {args: ['cosmic', ...words], env, files: inside ? files.filter(([name]) => !kept_from_agents(name)) : files, given});
      if (over) return this.command.stop(worker);
      live = true;
      if (missed.length) worker.postMessage({changes: missed});
      for (const message of waiting) worker.postMessage(message);
    }).catch(error => { say(`cosmic did not start: ${error.message}\n`); program.kill(134); });
    return program;
  }

  /** Whether the public is never asked for `host`, a plain one: a name or an address of a tailnet or a private network. */
  own(host) {
    if (host.includes(':')) return /^(f[cd][\da-f]{2}|fe[89ab][\da-f]):|^::1?$/.test(host);
    const [a, b, , d] = /^\d+(\.\d+){3}$/.test(host) ? host.split('.').map(Number) : [];
    if (d !== undefined) return a === 0 || a === 10 || a === 127 || (a === 100 && b >= 64 && b < 128) || (a === 169 && b === 254) || (a === 172 && b >= 16 && b < 32) || (a === 192 && b === 168);
    return !host.includes('.') || /\.(ts\.net|local|internal|localhost)$/.test(host) || (this.suffix !== '' && host.endsWith('.' + this.suffix));
  }
  /** Which way leads to `host`, a plain one: 'node', the tailnet and what its exit node carries, or 'browser', a public
   *  site. An `agent` has the browser's way alone, exit node or not; so have the companies whose keys the page puts in. */
  async route(host, agent = false) {
    if (Object.values(MODELS).some(model => new URL(model.origin).hostname === host)) return 'browser';
    if (this.own(host)) return 'node';
    const {address, out} = await this.cosmic('lookup', {host});
    return address || (out && !agent) ? 'node' : 'browser';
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

  /** Opens a program's connection. An agent has the models alone, and what it started has nothing, until the person says
   *  yes to a host: a machine of the tailnet would take it for the person, and any other could be told what it read.
   *  With a token kept, `git` reaches GitHub's API by the browser, exit node or not: only so the page puts it in. */
  async connect(kind, rest, program, to, on) {
    const early = [], {agent, inside} = program, gone = new AbortController();
    let write = bytes => early.push(bytes), close = () => { close = null; gone.abort(); };
    on(bytes => write(bytes), () => close?.());
    const cut = rest.lastIndexOf(':'), host = plain(rest.slice(0, cut)), port = Number(rest.slice(cut + 1)), tls = kind === 'tls';
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('not a port: ' + rest);
    // Asked before the name is looked up, which may tell the name to others.
    if (program.guarded && !(tls && !inside && port === 443 && models(host))) {
      if (!agent) throw new Error('an agent that a program starts reaches the models alone; one that you start in a terminal can ask you for more');
      await agent.reach(host, gone.signal);
    }
    const way = program.token && host === 'api.github.com' ? 'browser' : await this.route(host, program.guarded);
    if (close === null) return;
    const then = (writes, closes) => { write = writes; close = closes; };
    if (tls && way === 'browser') this.browser({host, port, agent: program.guarded, git: program.git}, to, then); else this.tcp({host, port}, to, then, tls);
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** A connection by the tab's node, to a machine of the tailnet or through its exit node, which speaks TLS there where `tls` is set. */
  tcp({host, port}, to, on, tls = false) {
    const early = [];
    let conn, closed = false, turn = Promise.resolve();
    const send = bytes => { for (let at = 0; at < bytes.length; at += SEND_MOST) piece(bytes.subarray(at, at + SEND_MOST)); };
    const piece = bytes => { turn = turn.then(() => this.cosmic('send', {conn, body: to64(bytes)})).catch(error => to({why: error.message})); };
    on(bytes => conn === undefined ? early.push(bytes) : send(bytes), () => { closed = true; if (conn !== undefined) { this.conns.delete(conn); turn.finally(() => this.cosmic('send', {conn}).catch(() => {})); } });
    this.dialing++;
    this.cosmic('dial', {host, port, tls}).then(got => {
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
  async fetched({host, port, agent, git}, {method, path, headers}, body, to, signal) {
    try {
      // A path that does not begin as one would go on with the host's name.
      if (!path?.startsWith('/')) throw new Error('not a path: ' + path);
      const url = new URL(`https://${host.includes(':') ? `[${host}]` : host}:${port}${path}`), kept = new Headers();
      let secret = false;
      for (const [name, value] of headers) if (!OWN_HEADERS.test(name)) kept.append(name, value);
      for (const [id, model] of Object.entries(MODELS)) {
        const at = kept.get('authorization') === 'Bearer ' + model.kept ? 'authorization' : kept.get('x-api-key') === model.kept ? 'x-api-key' : null;
        if (!at) continue;
        if (url.origin !== model.origin || /%2f|%5c/i.test(url.pathname) || !model.paths.test(url.pathname)) throw new Error(`the ${model.name} key goes to the models of ${new URL(model.origin).hostname} alone`);
        const {value} = await this.cosmic('secret', {name: id});
        kept.set(at, at === 'authorization' ? 'Bearer ' + value : value); secret = true;
        for (const [name, said] of Object.entries(model.headers ?? {})) kept.set(name, said);
      }
      if (kept.get('authorization') === 'Bearer ' + KEPT_TOKEN) {
        if (!git || url.origin !== 'https://api.github.com' || /%2f|%5c|%2e/i.test(url.pathname) || !TOKEN_FOR.some(([how, where]) => how === method && where.test(url.pathname))) throw new Error('the GitHub token goes to the repositories of api.github.com alone, for `git`');
        const {value} = await this.cosmic('secret', {name: 'github'});
        kept.set('authorization', 'Bearer ' + value); secret = true;
      }
      // GitHub takes the version of its API that it answers with anyway, and not every browser may name it.
      if (url.origin === 'https://api.github.com') kept.delete('x-github-api-version');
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
