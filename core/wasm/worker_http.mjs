// HTTP between a program and what is around it, in the words of HTTP/1.1, with one exchange a connection. At Cloudflare (worker.mjs) that is a
// request that came for the program's own server (`ask`), and one that the program makes of another (`fetched`). A page of the web
// has the second too: `new Host({schemes: {tls: fetched}})`.

const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8', {fatal: true});
/** The headers of one connection, which the next one has of its own. */
const HOP = /^(connection|keep-alive|proxy-connection|transfer-encoding|content-length|upgrade|te|trailer|expect)$/i;
/** How much waits to be read, by the program or by who asked, before more is taken; and the most bytes of a head. */
const WAITING_MOST = 1 << 20, HEAD_MOST = 1 << 18;

/** The words of a line of a head: UTF-8, or where they are not that, a letter for each byte, which the runtime writes as UTF-8. */
function words(line) {
  try { return decoder.decode(Uint8Array.from(line, letter => letter.charCodeAt(0))); } catch { return line; }
}

/** The bytes of one connection as they come, read as a head and a body. `taken` is called as they are read. */
export class Incoming {
  constructor() { Object.assign(this, {chunks: [], unread: 0, ended: false, wake: null, taken: null}); }
  // The host may use the memory of what it gives again.
  push(bytes) { this.chunks.push(bytes.slice()); this.unread += bytes.length; this.wake?.(); }
  end() { this.ended = true; this.wake?.(); }
  back(bytes) { if (bytes.length > 0) { this.chunks.unshift(bytes); this.unread += bytes.length; } }
  /** The next bytes, `most` of them at most, or null at the end. */
  async some(most = Infinity) {
    while (this.chunks.length === 0) {
      if (this.ended) return null;
      await new Promise(done => { this.wake = done; });
      this.wake = null;
    }
    const bytes = this.chunks.shift();
    this.unread -= bytes.length;
    if (bytes.length > most) this.back(bytes.subarray(most));
    this.taken?.();
    return bytes.subarray(0, most);
  }
  /** The bytes before the first `mark`, a letter for each, which it takes too. */
  async until(mark) {
    let all = new Uint8Array();
    for (;;) {
      const bytes = await this.some();
      if (!bytes) throw new Error('the connection ended before a whole message');
      const from = Math.max(0, all.length - mark.length + 1), more = new Uint8Array(all.length + bytes.length);
      more.set(all);
      more.set(bytes, all.length);
      all = more;
      for (let at = from; at + mark.length <= all.length; at++) {
        if (![...mark].every((letter, i) => all[at + i] === letter.charCodeAt(0))) continue;
        this.back(all.subarray(at + mark.length));
        return Array.from(all.subarray(0, at), byte => String.fromCharCode(byte)).join('');
      }
      if (all.length > HEAD_MOST) throw new Error('a head of more than 256 KB');
    }
  }
  /** The first line of a message, its headers, and how its body is told: its `length`, or null for one in chunks or to the end. */
  async head() {
    const [first, ...lines] = (await this.until('\r\n\r\n')).split('\r\n').map(words), headers = new Headers();
    let length = null, chunked = false;
    for (const line of lines) {
      const at = line.indexOf(':'), name = line.slice(0, at), value = line.slice(at + 1).trim();
      if (/^content-length$/i.test(name)) length = Number(value);
      if (/^transfer-encoding$/i.test(name)) chunked = /chunked/i.test(value);
      if (!HOP.test(name)) headers.append(name, value);
    }
    return {first, headers, chunked, length: chunked ? null : length};
  }
  /** The body, piece by piece. */
  async *body({chunked, length}) {
    for (;;) {
      let left = length ?? Infinity;
      if (chunked) {
        const size = await this.until('\r\n');
        if (!/^[\da-f]{1,12}\s*(;|$)/i.test(size)) throw new Error('a chunk with no size');
        left = parseInt(size, 16);
      }
      if (chunked && left === 0) return;
      while (left > 0) {
        const bytes = await this.some(left);
        if (!bytes && left === Infinity) return;
        if (!bytes) throw new Error('the connection ended before its message');
        left -= bytes.length;
        yield bytes;
      }
      if (!chunked) return;
      await this.until('\r\n');
    }
  }
  /** The body, once all of it is there. */
  async whole(head) {
    const parts = [];
    if (head.chunked || head.length) for await (const part of this.body(head)) parts.push(part);
    return new Uint8Array(await new Blob(parts).arrayBuffer());
  }
}

/** The headers as lines of a head, without those of one connection. */
export const lines = headers => [...headers].filter(([name]) => !HOP.test(name)).map(([name, value]) => `${name}: ${value}\r\n`).join('');

/** What `pieces` gives, as a stream that asks for each piece as it is read. */
const streamed = (pieces, closed) => new ReadableStream({
  async pull(to) {
    try {
      const {value, done} = await pieces.next();
      if (!done) return to.enqueue(value);
      to.close();
    } catch (error) { to.error(error); }
    closed();
  },
  cancel: closed,
});

/** Asks the server that listens at `port` of `host` for `request`, and resolves to its Response. `kept()` runs before any byte
 *  of the answer goes on. */
export async function ask(host, port, request, kept) {
  const url = new URL(request.url), length = request.headers.get('content-length'), chunked = request.body !== null && length === null;
  const came = new Incoming(), conn = host.connect(port, came);
  came.taken = conn.taken;
  const sized = request.body === null ? '' : chunked ? 'transfer-encoding: chunked\r\n' : `content-length: ${length}\r\n`;
  conn.write(encoder.encode(`${request.method} ${url.pathname}${url.search} HTTP/1.1\r\nhost: ${url.host}\r\nconnection: close\r\n${sized}` +
    lines([...request.headers].filter(([name]) => name !== 'host')) + '\r\n'));
  let over = false;
  const close = () => { over = true; conn.close(); };
  const send = async () => {
    for await (const bytes of request.body) {
      // A server that has answered may leave the rest of what it was sent.
      while (!over && !came.ended && conn.unsent() > WAITING_MOST) await new Promise(done => setTimeout(done, 5));
      if (over || came.ended) return;
      if (bytes.length === 0) continue;
      if (chunked) conn.write(encoder.encode(bytes.length.toString(16) + '\r\n'));
      conn.write(bytes.slice());
      if (chunked) conn.write(encoder.encode('\r\n'));
    }
    if (chunked) conn.write(encoder.encode('0\r\n\r\n'));
  };
  if (request.body) send().catch(close);
  try {
    const head = await came.head(), status = Number(head.first.split(' ')[1]);
    kept();
    // What the program compressed goes on as it is.
    const how = {status, headers: head.headers, encodeBody: head.headers.has('content-encoding') ? 'manual' : 'automatic'};
    if (request.method === 'HEAD' || [204, 205, 304].includes(status)) {
      close();
      if (request.method === 'HEAD' && head.length !== null) head.headers.set('content-length', head.length);
      return new Response(null, how);
    }
    const pieces = (async function* () { for await (const bytes of came.body(head)) { kept(); yield bytes; } })();
    const body = streamed(pieces, close);
    // Of a body with a known length, whoever asked is told it.
    return new Response(head.length === null ? body : body.pipeThrough(new FixedLengthStream(head.length)), how);
  } catch (error) {
    close();
    throw error;
  }
}

/** The bytes of a stream as they come. Safari's streams are no iterables. */
async function* read(stream) {
  const reader = stream.getReader();
  try { for (let part; !(part = await reader.read()).done;) yield part.value; } finally { reader.cancel().catch(() => {}); }
}

/** Gives a program what `body` has, as fast as it reads that: `at` has a `stopped`, and `taken`, which the host calls. */
export async function pour(body, stream, at) {
  for await (const bytes of read(body)) {
    if (at.stopped) return;
    stream.push(bytes);
    while (stream.unread > WAITING_MOST && !at.stopped) await new Promise(done => { at.taken = done; });
  }
}

/** What `fetch` of a browser is told besides, so that neither the page's cookies nor what the browser keeps are in what its program asks. */
const PAGE = {cache: 'no-store', credentials: 'omit', referrerPolicy: 'no-referrer'};
/** The headers that say nothing of who asks, which cosmic/http/fetch.tl too sends to another origin. */
const PLAIN = /^(accept|accept-encoding|accept-language|cache-control|content-length|content-type|range|if-.*)$/;

/** The scheme `tls:` of host.mjs: the program writes a request in the clear to the host and port that `url` names, and `reach`
 *  makes it, as `fetch` does. It follows no redirect, which the program's own client does.
 *
 *  A browser's `fetch` differs from Cloudflare's, and so does what the program gets of it. It sends a body once all of it is there,
 *  with no word of how far it is, so one that takes more than the client's `low_speed_ns` fails. It does not say that it undid a
 *  compression, so the program is told no length. It passes on no cookie, either way. It reads only what a site lets other pages
 *  read (CORS). It does not say where a redirect leads, so that is asked by going there, for a GET or a HEAD with no header that may
 *  say who asks: such a one could be led elsewhere without it. Another request that is led on fails, and so does each of a program
 *  that is `held` to some hosts, as it may not be led to others. */
export const fetching = reach => Object.assign((url, stream, held) => {
  const came = new Incoming(), gone = new AbortController(), page = typeof FixedLengthStream === 'undefined', handler = {
    stopped: false, taken: null,
    write: bytes => came.push(bytes),
    unsent: () => came.unread,
    close: () => { handler.stopped = true; gone.abort(); came.end(); handler.taken?.(); },
  };
  came.taken = () => stream.host.shared.changed();
  (async () => {
    const head = await came.head(), [method, path] = head.first.split(' ');
    if (!path?.startsWith('/')) throw new Error('not a path: ' + path);
    const {headers} = head, to = `https://${url.slice(4)}${path}`, how = {method, signal: gone.signal, ...page && PAGE};
    headers.delete('host');
    // Some browsers send it, and then first ask the site whether they may.
    if (page) headers.delete('user-agent');
    let body;
    if (page && (head.chunked || head.length)) body = await came.whole(head);
    else if (head.chunked || head.length) body = streamed(came.body(head), () => {});
    if (!page && head.length) body = body.pipeThrough(new FixedLengthStream(head.length));
    const asked = more => reach(to, {...how, ...more}).catch(error => {
      throw page && error instanceof TypeError ? new Error(`the browser did not reach it, or it does not let other pages read it (CORS): ${error.message}`) : error;
    });
    const answer = await asked({headers, redirect: 'manual', body});
    if (answer.type === 'opaqueredirect') {
      const plain = !held && /^(GET|HEAD)$/.test(method) && [...headers.keys()].every(name => PLAIN.test(name));
      const led = plain ? await asked({headers, redirect: 'follow'}) : null;
      led?.body?.cancel().catch(() => {});
      if (!led?.redirected) throw new Error('it leads this request elsewhere, and the browser does not say where: name the address that it leads to');
      stream.push(encoder.encode(`HTTP/1.1 302 Found\r\nconnection: close\r\ncontent-length: 0\r\nlocation: ${led.url}\r\n\r\n`));
      return stream.end();
    }
    // The runtime undoes these two, by these very names, and then neither that nor the length holds. A browser undoes all that it asks for.
    const undone = method !== 'HEAD' && (page || /^(gzip|br)$/.test(answer.headers.get('content-encoding'))), length = answer.headers.get('content-length');
    const told = [...answer.headers].filter(([name]) => !undone || name !== 'content-encoding');
    const sized = length !== null && !undone ? `content-length: ${length}\r\n` : '';
    stream.push(encoder.encode(`HTTP/1.1 ${answer.status} ${answer.statusText}\r\nconnection: close\r\n${sized}${lines(told)}\r\n`));
    if (answer.body) await pour(answer.body, stream, handler);
    stream.end();
  })().catch(error => { if (!handler.stopped) stream.fail(error.message); });
  stream.opened();
  return handler;
}, {direct: true});
export const fetched = fetching((url, how) => fetch(url, how));
