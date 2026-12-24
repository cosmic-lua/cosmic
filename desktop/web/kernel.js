// The page's part of a program's system calls: it starts programs, joins their streams to the tailnet, to the browser's
// own fetch or to one another, and keeps their files.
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
const REQUEST_MOST = 32 << 20, FILE_MOST = 24 << 20, SEND_MOST = 1 << 20;

const joined = parts => {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
};

export class Kernel {
  /** `cosmic(what, more)` asks the tab's own program, and `command` is the command line (parts.js). */
  constructor(cosmic, command) { Object.assign(this, {cosmic, command, suffix: '', conns: new Map(), early: [], dialing: 0, live: new Set(), files: new Map(), saving: Promise.resolve()}); }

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
  /** The text of the file `path`; undefined where there is none. */
  async text(path) { const found = (await this.home()).find(([name]) => name === path); return found && decoder.decode(found[1]); }
  /** Writes a file, and gives it to every running program but `from`, which wrote it. */
  async write(path, bytes, from) {
    if (bytes.length > FILE_MOST) throw new Error('a file here holds 24 MB at most');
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

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints, and `parent` the stream of a program that started it.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did.
   *  `typed`: the shell of a terminal starts it, for the person.
   *  `draws`: the columns and rows of the terminal that shows what it prints, which draws pictures. */
  start(words, {out, parent, serve, env: own = {}, agent = false, typed = false, draws}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], children = new Map(), closers = new Map();
    let finish, live = false, over = false;
    const missed = [], git = typed && !agent && words[0] === 'git';
    const program = {git, token: false, lost: new Set(),
      words, shell: !!serve, agent: agent || words.slice(0, 4).includes('agent'), tell: changes => { if (live) worker.postMessage({changes}); else missed.push(...changes); },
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
    worker.onmessage = ({data}) => {
      if (over) return;
      if (data.out) return out(data.out, data.fd);
      if (data.put) return this.save(data.put, data.gone, say, program);
      // A program whose file was refused did not do what it says it did.
      if ('exit' in data) return void this.saving.then(() => program.kill(data.exit || (program.lost.size ? 5 : 0)));
      if (data.write) return writers.get(data.write)?.(data.bytes);
      if (data.close) { closers.get(data.close)?.(); closers.delete(data.close); writers.delete(data.close); return; }
      const id = data.open, to = message => { if (!over) worker.postMessage({stream: id, ...message}); };
      const fail = why => to({why}), url = String(data.url), [kind] = url.split(':', 1), rest = url.slice(kind.length + 1);
      const on = (write, close) => { writers.set(id, write); closers.set(id, close); };
      if (serve?.(kind, rest, to, on)) return;
      if (kind === 'tcp' || kind === 'tls') this.connect(kind, rest, program, to, on).catch(error => fail(error.message));
      else if (kind === 'run') {
        const [number, list] = [rest.slice(0, rest.indexOf(':')), rest.slice(rest.indexOf(':') + 1)];
        const child = {early: [], print: null};
        child.program = this.start(JSON.parse(list), {parent: to, agent: program.agent, env: own, out: bytes => child.print ? child.print({bytes}) : child.early.push(bytes)});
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
      await this.command.start(worker, {args: ['cosmic', ...words], env, files});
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
  /** Which way leads to `host`, a plain one: 'node', the tailnet, the WireGuard tunnel and what an exit node carries, or 'browser', a public
   *  site. An `agent` has the browser's way alone, exit node or not; so have the companies whose keys the page puts in. */
  async route(host, agent = false) {
    if (Object.values(MODELS).some(model => new URL(model.origin).hostname === host)) return 'browser';
    if (this.own(host)) return 'node';
    const {address, out, own} = await this.cosmic('lookup', {host, agent});
    return own || address || (out && !agent) ? 'node' : 'browser';
  }
  /** Opens a program's connection. With a token kept, `git` reaches GitHub's API by the browser, exit node or not: only so the page puts it in.
   *  What a model's agent runs has the public web alone: a machine of the tailnet would
   *  take it for the person. */
  async connect(kind, rest, program, to, on) {
    const early = [];
    let write = bytes => early.push(bytes), close = () => { close = null; };
    on(bytes => write(bytes), () => close?.());
    const cut = rest.lastIndexOf(':'), host = plain(rest.slice(0, cut)), port = Number(rest.slice(cut + 1)), way = program.token && host === 'api.github.com' ? 'browser' : await this.route(host, program.agent);
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('not a port: ' + rest);
    if (close === null) return;
    if (program.agent && (kind === 'tcp' || way === 'node')) throw new Error('the agent reaches neither the tailnet nor the WireGuard tunnel from this tab');
    const then = (writes, closes) => { write = writes; close = closes; };
    if (kind === 'tls' && way === 'browser') this.browser({host, port, agent: program.agent, git: program.git}, to, then); else this.tcp({host, port}, to, then, kind === 'tls');
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** A connection by the tab's node, to a machine of the tailnet, or through the WireGuard tunnel or the exit node, which speaks TLS there where `tls` is set. */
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
