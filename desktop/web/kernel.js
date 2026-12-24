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
/** What a program holds in place of the OpenRouter key, which only this page puts in, for openrouter.ai alone. */
export const KEPT_KEY = 'sk-or-v1-kept-by-this-tab';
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
  /** `cosmic(what, more)` asks the tab's own program, and `loading` resolves to the module of the command line. */
  constructor(cosmic, loading) { Object.assign(this, {cosmic, loading, suffix: '', conns: new Map(), early: [], dialing: 0, live: new Set(), files: new Map(), saving: Promise.resolve()}); }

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
      for (const [path, bytes] of put) await this.write(path, bytes, from).catch(error => { whole = false; say(`${path} was not kept: ${error.message}\n`); });
      // A file moved to a name that is refused stays where it was.
      if (whole) for (const path of gone) await this.remove(path, from).catch(() => {});
    });
  }

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints, and `parent` the stream of a program that started it.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did. */
  start(words, {out, parent, serve, env: own = {}, agent = false}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], children = new Map(), closers = new Map();
    let finish, live = false, over = false;
    const missed = [];
    const program = {
      words, shell: !!serve, agent: agent || words.slice(0, 4).includes('agent'), tell: changes => { if (live) worker.postMessage({changes}); else missed.push(...changes); },
      done: new Promise(done => { finish = done; }),
      input: bytes => { if (live) worker.postMessage({input: bytes}); else waiting.push(bytes); },
      end: () => program.input(new Uint8Array()),
      kill: (status = 130) => {
        if (over) return;
        over = true; this.live.delete(program);
        worker.terminate();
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
      if ('exit' in data) return program.kill(data.exit);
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
    Promise.all([this.loading(), this.home(), this.cosmic('hello')]).then(([module, files, {openrouter}]) => {
      if (over) return;
      const env = {HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', LANG: 'C.UTF-8', COSMIC_BUILD_CACHE: '0', ...(openrouter ? {OPENROUTER_API_KEY: KEPT_KEY, COSMIC_AGENT_PROVIDER: 'openrouter'} : {}), ...own};
      worker.postMessage({module, args: ['cosmic', ...words], env, files});
      live = true;
      if (missed.length) worker.postMessage({changes: missed});
      for (const bytes of waiting) worker.postMessage({input: bytes});
    }).catch(error => { say(`cosmic did not start: ${error.message}\n`); program.kill(134); });
    return program;
  }

  /** Whether only a tailnet can have `host`, joined or not: the public is never asked for it. */
  own(host) { return (!host.includes('.') && !host.includes(':')) || /\.ts\.net\.?$/i.test(host) || (this.suffix !== '' && host.toLowerCase().replace(/\.$/, '').endsWith('.' + this.suffix)); }
  /** Which way leads to `host`: 'node', the tailnet, or 'browser', a public site. */
  async route(host) {
    if (!/^(\[?[\da-f:.]*:[\da-f:.]*\]?|[\w.-]+)$/i.test(host)) throw new Error('not the name of a host: ' + host);
    if (this.own(host)) return 'node';
    return (await this.cosmic('lookup', {host})).address ? 'node' : 'browser';
  }
  /** Opens a program's connection. What a model's agent runs has the public web alone: a machine of the tailnet would
   *  take it for the person. */
  async connect(kind, rest, program, to, on) {
    const early = [];
    let write = bytes => early.push(bytes), close = () => { close = null; };
    on(bytes => write(bytes), () => close?.());
    const way = await this.route(rest.slice(0, rest.lastIndexOf(':')).replace(/^\[|\]$/g, ''));
    if (close === null) return;
    if (program.agent && (kind === 'tcp' || way === 'node')) throw new Error('the agent does not reach the tailnet from this tab');
    const then = (writes, closes) => { write = writes; close = closes; };
    if (kind === 'tls' && way === 'browser') this.browser(rest, to, then); else this.tcp(rest, to, then, kind === 'tls');
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** A connection to a machine of the tailnet, by the tab's node, which speaks TLS there where `tls` is set. */
  tcp(rest, to, on, tls = false) {
    const cut = rest.lastIndexOf(':'), early = [];
    let conn, closed = false, turn = Promise.resolve();
    const send = bytes => { for (let at = 0; at < bytes.length; at += SEND_MOST) piece(bytes.subarray(at, at + SEND_MOST)); };
    const piece = bytes => { turn = turn.then(() => this.cosmic('send', {conn, body: to64(bytes)})).catch(error => to({why: error.message})); };
    on(bytes => conn === undefined ? early.push(bytes) : send(bytes), () => { closed = true; if (conn !== undefined) { this.conns.delete(conn); turn.finally(() => this.cosmic('send', {conn}).catch(() => {})); } });
    this.dialing++;
    this.cosmic('dial', {host: rest.slice(0, cut), port: Number(rest.slice(cut + 1)), tls}).then(got => {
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
  browser(rest, to, on) {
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
      this.fetched(rest, head, body, to, stop.signal);
    };
    on(bytes => { try { take(bytes); } catch (error) { sent = true; to({why: error.message}); } }, () => stop.abort());
    to({opened: true});
  }
  async fetched(rest, {method, path, headers}, body, to, signal) {
    try {
      const url = new URL('https://' + rest.replace(/:443$/, '') + path), kept = new Headers();
      let secret = false;
      for (const [name, value] of headers) if (!OWN_HEADERS.test(name)) kept.append(name, value);
      if (kept.get('authorization') === 'Bearer ' + KEPT_KEY) {
        if (url.origin !== 'https://openrouter.ai' || /%2f|%5c/i.test(url.pathname) || !/^\/api\/v1\/(chat\/completions|responses|messages|models|generation)(\/|$)/.test(url.pathname)) throw new Error('the OpenRouter key goes to the models of openrouter.ai alone');
        const {value} = await this.cosmic('secret', {name: 'openrouter'});
        kept.set('authorization', 'Bearer ' + value); secret = true;
      }
      const answer = await fetch(url, {method, headers: kept, body: method === 'GET' || method === 'HEAD' ? undefined : body, signal,
        credentials: 'omit', referrerPolicy: 'no-referrer', redirect: secret ? 'error' : 'follow'});
      let text = `HTTP/1.1 ${answer.status} ${answer.statusText || 'OK'}\r\nconnection: close\r\n`;
      for (const [name, value] of answer.headers) if (!/^(content-length|content-encoding|transfer-encoding|connection)$/.test(name)) text += `${name}: ${value}\r\n`;
      to({bytes: encoder.encode(text + '\r\n')});
      if (answer.body) for (let reader = answer.body.getReader(), part; !(part = await reader.read()).done;) to({bytes: part.value});
      to({end: true});
    } catch (error) {
      if (!signal.aborted) to({why: error instanceof TypeError ? `${rest.replace(/:443$/, '')}: the browser did not reach it, or the site does not let other pages read it (CORS)` : error.message});
    }
  }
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
