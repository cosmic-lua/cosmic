// A cosmic web server as a Worker at Cloudflare, which cosmic/cloudflare/deploy.tl puts there: `program.wasm` beside this file is the
// program, built for wasm. One Durable Object runs it and keeps its files, and every request goes to it. With COPIES `near`,
// each of Cloudflare's places that people come in at has an object of its own instead, close to it, and none keeps files.
//
// - The program is started for the first request, and is stopped with no word some time after the last one. Its next start has
//   what its files under /data held as its last answer went out (worker_files.mjs). /data is its working directory and its
//   HOME; all else is in memory.
// - It gets each request at the first port that it listens at. X-Forwarded-For and X-Forwarded-Proto say who asks and how, as from
//   a proxy on the loopback, and nothing that the client sent in their place is left.
// - Its environment is the Worker's variables and secrets, and the address of each store it is given (worker_stores.mjs).
// - It reaches others by `fetch` for https, and by a socket for `tcp:`.
//
// TODO: hand a WebSocket on: a request for one comes to the program as a plain GET. It waits on a program that needs one.
import {connect} from 'cloudflare:sockets';
import {DurableObject} from 'cloudflare:workers';
import program from './program.wasm';
import {Host} from './host.mjs';
import {DurableFiles} from './worker_files.mjs';
import {ask, fetching, pour} from './worker_http.mjs';
import {HOST, stores} from './worker_stores.mjs';

/** The scheme `tcp:` of host.mjs. The runtime refuses the addresses of Cloudflare's own, of private networks, and port 25. */
function tcp(url, stream) {
  const [, hostname, port] = /^tcp:(.*):(\d+)$/.exec(url), socket = connect({hostname, port: Number(port)}), writer = socket.writable.getWriter();
  let unsent = 0;
  const failed = error => { if (!handler.stopped) stream.fail(error.message); };
  const handler = {
    stopped: false, taken: null,
    write: bytes => {
      unsent += bytes.length;
      writer.write(bytes.slice()).then(() => { unsent -= bytes.length; stream.host.shared.changed(); }, failed);
    },
    unsent: () => unsent,
    // What was written goes out first.
    close: () => { handler.stopped = true; handler.taken?.(); writer.close().catch(() => {}).then(() => socket.close()).catch(() => {}); },
  };
  socket.closed.catch(() => {});
  socket.opened.then(() => { stream.opened(); return pour(socket.readable, stream, handler); }).then(() => stream.end(), failed);
  return handler;
}
tcp.direct = true;

/** Gives the log what the program prints, a line at a time. */
function log() {
  const held = {1: '', 2: ''}, decoders = {1: new TextDecoder(), 2: new TextDecoder()};
  return (fd, bytes) => {
    const lines = (held[fd] + decoders[fd].decode(bytes, {stream: true})).split('\n');
    held[fd] = lines.pop();
    for (const line of lines) (fd === 1 ? console.log : console.error)(line);
  };
}

export class Program extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.files = env.COPIES === 'near' ? null : new DurableFiles(ctx.storage);
    const words = Object.entries(env).filter(([name, value]) => name !== 'COPIES' && typeof value === 'string');
    const store = stores(env), fetched = fetching((url, how) => (new URL(url).hostname === HOST ? store.fetch(url, how) : fetch(url, how)));
    const kept = way => Object.assign((url, stream) => {
      const handler = way(url, stream), {write} = handler;
      // What the program tells others is not to be ahead of what it keeps.
      return Object.assign(handler, {write: bytes => { this.commit(); write(bytes); }});
    }, {direct: true});
    this.host = new Host({args: ['program'], env: {HOME: '/data', ...Object.fromEntries(words), ...store.words, PWD: '/data'}, schemes: {tcp: kept(tcp), tls: kept(fetched)}, out: log()});
    this.host.parents('/data/');
    if (this.files) this.host.mount('/data', this.files);
    ctx.blockConcurrencyWhile(() => this.started());
  }
  /** Keeps what the program wrote. Where Cloudflare refuses that, the program holds more in memory than its files have, so the next request starts it anew from those. */
  commit() {
    try { this.files?.commit(); } catch (error) {
      console.error(String(error?.stack ?? error));
      this.ctx.abort('its files could not be kept');
      throw error;
    }
  }
  /** Runs the program, and resolves once it listens. */
  async started() {
    let ended = null;
    this.host.run(program).then(status => `it ended with ${status}`, error => String(error?.stack ?? error)).then(why => {
      ended = why;
      console.error('the program is over: ' + why);
      // The next request starts it anew.
      if (this.listens) this.ctx.abort('the program is over');
    });
    while (this.host.shared.ports.size === 0) {
      if (ended !== null) throw new Error('the program is over: ' + ended);
      await new Promise(done => setTimeout(done, 1));
    }
    this.listens = true;
  }
  async fetch(request) {
    const [port] = this.host.shared.ports.keys();
    return ask(this.host, port, request, () => this.commit());
  }
}

export default {
  async fetch(request, env) {
    const headers = new Headers(request.headers), client = headers.get('cf-connecting-ip');
    for (const name of ['forwarded', 'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto']) headers.delete(name);
    if (client) headers.set('x-forwarded-for', client);
    headers.set('x-forwarded-proto', new URL(request.url).protocol.slice(0, -1));
    try {
      const name = env.COPIES === 'near' ? `near ${request.cf?.colo}` : 'one';
      return await env.PROGRAM.get(env.PROGRAM.idFromName(name)).fetch(new Request(request, {headers, redirect: 'manual'}));
    } catch (error) {
      console.error(String(error?.stack ?? error));
      return new Response('the program did not answer: its log says why\n', {status: 502});
    }
  },
};
