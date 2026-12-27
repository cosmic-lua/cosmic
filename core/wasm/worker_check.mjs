// Checks worker.mjs in Cloudflare's own runtime on this machine, with internal/ci/testdata/wasm/cmd/worker as the program:
//
//   node core/wasm/worker_check.mjs WRANGLER [PORT]
//
// WRANGLER is that program. The cosmic in bin/ builds the program, so it is to carry a core for wasm.

import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {request} from 'node:http';
import {createServer} from 'node:net';
import {tmpdir} from 'node:os';
import {gunzipSync} from 'node:zlib';
import {Host} from './host.mjs';
import {Incoming, ask, fetched} from './worker_http.mjs';

const [wrangler, port = '8791'] = process.argv.slice(2), here = import.meta.dirname, tree = `${here}/../..`;
const sleep = ms => new Promise(done => setTimeout(done, ms)), ok = what => console.log('ok   ' + what);

/** A message is read the same however its bytes are cut. */
async function cuts() {
  const text = 'HTTP/1.1 200 OK\r\nA: é\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n1;x=y\r\n!\r\n0\r\n\r\n', bytes = Buffer.from(text);
  for (let size = 1; size <= bytes.length; size++) {
    const came = new Incoming(), said = [];
    (async () => { for (let at = 0; at < bytes.length; at += size) { came.push(bytes.subarray(at, at + size)); if (at % 3 === 0) await null; } })();
    const head = await came.head();
    assert.deepEqual([head.first, head.chunked, head.length], ['HTTP/1.1 200 OK', true, null]);
    for await (const part of came.body(head)) said.push(part);
    assert.equal(Buffer.concat(said).toString(), 'hello!');
  }
  const latin = new Incoming();
  latin.push(Buffer.from('HTTP/1.1 200 OK\r\nA: \xe9\r\nB: \xc3\xa9\r\n\r\n', 'latin1'));
  const {headers} = await latin.head();
  assert.deepEqual([headers.get('a'), headers.get('b')], ['é', 'é'], 'a line that is not UTF-8');
  for (const [head, sent] of [[{length: 5}, 'four'], [{chunked: true, length: null}, '5\r\nab'], [{chunked: true, length: null}, 'zz\r\n']]) {
    const came = new Incoming();
    came.push(Buffer.from(sent));
    came.end();
    await assert.rejects(async () => { for await (const _ of came.body(head)); }, `${sent} is a whole body`);
  }
  ok('messages, cut at any byte');
}

/** What a program asks of others by https goes by fetch, and comes back as HTTP/1.1. */
async function asks() {
  const {fetch} = globalThis, asked = [];
  globalThis.FixedLengthStream = class extends TransformStream { constructor() { super(); } };
  globalThis.fetch = async (url, how) => {
    asked.push([url, how.method, how.headers.get('x-a'), how.headers.has('host'), how.redirect, how.body ? await new Response(how.body).text() : null]);
    if (url.endsWith('/refused')) throw new Error('refused there');
    const as = /[/](zstd|GZIP)$/.exec(url)?.[1] ?? (how.method === 'HEAD' ? 'gzip' : null);
    if (as) return new Response(how.method === 'HEAD' ? null : 'as it came', {headers: {'content-encoding': as, 'content-length': '10'}});
    return new Response('moved', {status: 302, headers: {location: '/x', 'content-encoding': 'gzip', 'content-length': '3'}});
  };
  try {
    const run = async text => {
      const host = new Host({out: () => {}, schemes: {tls: fetched}}), stream = host.openUrl('tls:a.example:443');
      stream.write(Buffer.from(text));
      while (!stream.ended) await sleep(1);
      if (stream.failed) return 'failed';
      const into = new Uint8Array(1000);
      return Buffer.from(into.subarray(0, stream.read(into))).toString();
    };
    const said = 'HTTP/1.1 302 \r\nconnection: close\r\nlocation: /x\r\n\r\nmoved';
    assert.equal((await run('GET /a?b HTTP/1.1\r\nHost: a.example\r\nX-A: 1\r\n\r\n')).replace(/content-type.*\r\n/, ''), said);
    assert.equal((await run('POST /b HTTP/1.1\r\nHost: a.example\r\nContent-Length: 4\r\n\r\nbody')).replace(/content-type.*\r\n/, ''), said);
    assert.equal(await run('GET /refused HTTP/1.1\r\n\r\n'), 'failed');
    assert.equal(await run('GET @b.example/ HTTP/1.1\r\n\r\n'), 'failed');
    for (const as of ['zstd', 'GZIP']) assert.match(await run(`GET /${as} HTTP/1.1\r\n\r\n`), new RegExp(`content-length: 10\r\n.*content-encoding: ${as}\r\n.*\r\nas it came$`, 's'));
    assert.match(await run('HEAD /a HTTP/1.1\r\n\r\n'), /content-length: 10\r\n.*content-encoding: gzip\r\n/s);
    assert.deepEqual(asked.slice(0, 3), [['https://a.example:443/a?b', 'GET', '1', false, 'manual', null], ['https://a.example:443/b', 'POST', null, false, 'manual', 'body'],
      ['https://a.example:443/refused', 'GET', null, false, 'manual', null]]);
  } finally { globalThis.fetch = fetch; }
  ok('requests of the program');
}

/** The program with no runtime around it: what is kept before an answer goes on, whoever goes away, and that one that nobody asks
 *  waits with no timer, which would keep the object in memory. */
async function alone(program) {
  const {setTimeout: real, clearTimeout: clear} = globalThis, timers = new Set();
  const host = new Host({args: ['program'], env: {PWD: '/data', HOME: '/data'}, out: () => {}});
  host.parents('/data/');
  host.run(await WebAssembly.compile(program)).catch(() => {});
  while (host.shared.ports.size === 0) await sleep(1);
  const [port] = host.shared.ports.keys(), events = [], to = (path, kept, how) => ask(host, port, new Request('http://a.example' + path, how), kept);

  const kept = () => events.push('kept'), said = (await to('/endless', kept)).body.getReader();
  assert.deepEqual(events, ['kept'], 'the files are kept before the head goes on');
  for (let i = 0; i < 3; i++) {
    const before = events.length;
    await said.read();
    // One more piece may wait to be read.
    assert(events.length > before || events.length > i + 2, 'the files are kept before each piece goes on');
  }
  const told = async () => (await (await to('/closed', kept)).text()).split(' ').map(Number);
  await sleep(200);
  assert((await told())[1] < 10_000_000, 'the program makes what nobody reads');
  await said.cancel();
  for (let i = 0; (await told())[0] !== 1; i++) { assert(i < 100, 'the program goes on for nobody'); await sleep(10); }
  await assert.rejects(to('/visit', () => { throw new Error('a full disk'); }), /a full disk/);
  let times = 0;
  const cut = await to('/news', () => { if (++times > 1) throw new Error('a full disk'); });
  await assert.rejects(cut.text(), /a full disk/);

  globalThis.setTimeout = (done, ms) => { const timer = real(() => { timers.delete(timer); done(); }, ms); timers.add(timer); return timer; };
  globalThis.clearTimeout = timer => { timers.delete(timer); clear(timer); };
  try {
    await (await to('/visit', kept)).text();
    for (let i = 0; timers.size > 0; i++) { assert(i < 200, 'a timer waits though nobody asks'); await new Promise(done => real(done, 10)); }
    // Not only between two of them.
    await new Promise(done => real(done, 300));
    assert.equal(timers.size, 0, 'a timer waits though nobody asks');
  } finally { Object.assign(globalThis, {setTimeout: real, clearTimeout: clear}); }

  // A program that does not read what it is sent: no more is taken of whoever sends it.
  let pulled = 0;
  const body = new ReadableStream({async pull(to) { pulled++; await sleep(1); to.enqueue(new Uint8Array(1000)); }}, {highWaterMark: 0});
  let end;
  const full = {connect: (_, came) => { end = () => came.end(); return {write: () => {}, unsent: () => 1 << 21, close: () => {}, taken: () => {}}; }};
  const asked = ask(full, 1, new Request('http://a.example/', {method: 'POST', body, duplex: 'half'}), kept);
  await sleep(50);
  assert(pulled < 5, `${pulled} pieces were taken`);
  end();
  await assert.rejects(asked);
  ok('a program alone');
}

const folder = mkdtempSync(`${tmpdir()}/worker-check-`), at = `http://127.0.0.1:${port}`;
let server = null, log = '';
function start() {
  server = spawn(wrangler, ['dev', '--port', port], {cwd: `${folder}/worker`, detached: true, env: {...process.env, WRANGLER_SEND_METRICS: 'false', CI: '1'}});
  for (const out of [server.stdout, server.stderr]) out.on('data', text => { log += text; });
}
/** Ends the runtime at once, as a machine that stops. */
async function stop() {
  if (!server) return;
  const over = new Promise(done => server.once('exit', done));
  try { process.kill(-server.pid, 'SIGKILL'); } catch { /* It ended. */ }
  await over;
  server = null;
}
const get = async (path, how) => { const got = await fetch(at + path, how); return {status: got.status, headers: got.headers, bytes: Buffer.from(await got.arrayBuffer())}; };
const text = async (path, how) => { const got = await get(path, how); assert.equal(got.status, 200, `${path}: ${got.status} ${got.bytes}`); return got.bytes.toString(); };
async function up() {
  for (let i = 0; ; i++) {
    if (await fetch(at + '/none').then(got => got.status === 204, () => false)) return;
    if (i > 150) throw new Error('the program does not answer');
    await sleep(200);
  }
}
/** The answer as it comes on the wire, which `fetch` would open. */
const raw = (path, headers) => new Promise((done, failed) => request(at + path, {headers}, got => {
  const parts = [];
  got.on('data', part => parts.push(part)).on('end', () => done({headers: got.headers, bytes: Buffer.concat(parts)}));
}).on('error', failed).end());

try {
  await cuts();
  await asks();
  cpSync(`${tree}/internal/ci/testdata/wasm`, `${folder}/program`, {recursive: true});
  execFileSync(`${tree}/bin/cosmic`, ['build', '--arch', 'wasi-wasm32', '-o', `${folder}/out`, 'cmd/worker'], {cwd: `${folder}/program`, stdio: 'inherit'});
  await alone(readFileSync(`${folder}/out/worker`));
  mkdirSync(`${folder}/worker`);
  for (const name of ['worker.mjs', 'worker_http.mjs', 'worker_stores.mjs', 'host.mjs']) copyFileSync(`${here}/${name}`, `${folder}/worker/${name}`);
  // Less room, so that blocks leave memory and come back.
  const files = readFileSync(`${here}/worker_files.mjs`, 'utf8'), small = files.replace('DIRTY_MOST = 128, HELD_MOST = 384', 'DIRTY_MOST = 4, HELD_MOST = 6');
  assert.notEqual(small, files);
  // As Cloudflare does where the day has no more room.
  const refusing = small.replace('  put() {\n', "  put() {\n    if ([...this.changed].some(({path}) => /refused$/.test(path))) throw new Error('no more today');\n");
  assert.notEqual(refusing, small);
  writeFileSync(`${folder}/worker/worker_files.mjs`, refusing);
  copyFileSync(`${folder}/out/worker`, `${folder}/worker/program.wasm`);
  const config = {name: 'check', main: 'worker.mjs', compatibility_date: '2026-12-01', vars: {GIVEN: 'given'},
    durable_objects: {bindings: [{name: 'PROGRAM', class_name: 'Program'}]}, migrations: [{tag: '1', new_sqlite_classes: ['Program']}],
    d1_databases: [{binding: 'DB', database_name: 'check', database_id: 'check'}], kv_namespaces: [{binding: 'CACHE', id: 'check'}]};
  const configure = vars => writeFileSync(`${folder}/worker/wrangler.json`, JSON.stringify({...config, vars: {...config.vars, ...vars}}));
  configure({});
  start();
  await up();

  assert.equal(await text('/head?a=%20b', {headers: {'x-forwarded-for': '192.0.2.1', 'x-forwarded-proto': 'gopher', forwarded: 'for=192.0.2.1', 'x-said': Buffer.from('é').toString('latin1')}}).then(said => said.replace(/ (127\.0\.0\.1|::1|none) http /, ' CLIENT http ')),
    `GET /head?a=%20b 127.0.0.1:${port} CLIENT http none é given /data /data`);
  const head = await get('/head', {method: 'HEAD'});
  assert.deepEqual([head.status, head.bytes.length, head.headers.getSetCookie()], [200, 0, ['a=1', 'b=2']]);
  assert.equal((await get('/large?image/png', {method: 'HEAD'})).headers.get('content-length'), '1500000');
  assert.equal((await get('/nowhere')).status, 404);
  ok('a request and its answer');

  const large = 'a line of text\n'.repeat(100000), plain = await raw('/large?image/png', {'accept-encoding': 'identity'}), zipped = await raw('/large?text/plain', {'accept-encoding': 'gzip'});
  assert(plain.bytes.toString() === large && plain.headers['content-encoding'] === undefined);
  assert.equal(plain.headers['content-length'], String(large.length), 'the length of what is not compressed');
  assert(zipped.headers['content-encoding'] === 'gzip' && gunzipSync(zipped.bytes).toString() === large, 'what the program compressed');
  const sent = randomBytes(5_000_000);
  assert((await get('/echo', {method: 'POST', body: sent})).bytes.equals(sent), 'a body of a known length');
  const pieces = (async function* () { for (let i = 0; i < sent.length; i += 70000) yield sent.subarray(i, i + 70000); })();
  assert((await get('/echo', {method: 'POST', body: pieces, duplex: 'half'})).bytes.equals(sent), 'a body in pieces');
  assert.equal((await get('/echo', {method: 'POST', body: Buffer.alloc(9_000_000)}).catch(() => ({status: 413}))).status, 413);
  assert.equal(await text('/news'), 'news 2\nnews 1\nnews 0\n');
  assert.equal(await text('/beneath'), 'slept');
  ok('bodies');

  const echo = createServer(socket => socket.on('data', bytes => socket.end(bytes.toString().toUpperCase()))).listen(0, '127.0.0.1');
  await new Promise(done => echo.once('listening', done));
  assert.equal(await text('/tcp?' + echo.address().port), 'PING');
  echo.close();
  ok('a connection by TCP');

  assert.equal(await text('/d1'), 'integer 7 number 0.5 text é null  blob ff00 | a a | integer n7 3 real i1 null 9223372036854775807 | changes 1 id 1 | refused | nothing of a batch that fails: 1 | stale 1');
  assert.equal(await text('/kv'), 'false | é\0\xff kept | a/b? c0 | false');
  // Whoever has the program ask for an address of theirs reaches no store.
  assert.match(await text('/ask?https://stores.internal/kv/CACHE/values/c0'), /^403 /);
  ok('D1 and KV');

  for (let seed = 1; seed <= 12; seed++) {
    const sum = await text('/change?' + seed);
    if (seed % 3 === 0) { await stop(); start(); await up(); }
    assert.equal(await text('/sum'), sum, `the files of seed ${seed}`);
    if (seed % 3 === 0) {
      // The files in memory went with the runtime, and both begin again as nothing.
      await stop();
      rmSync(`${folder}/worker/.wrangler`, {recursive: true, force: true, maxRetries: 20, retryDelay: 200});
      start();
      await up();
    }
  }
  ok('files, over restarts');

  // The runtime stops while visits come: each that was answered is kept.
  let answered = 0;
  for (let round = 0; round < 3; round++) {
    const visits = Array.from({length: 8}, async () => {
      for (;;) {
        const said = await fetch(at + '/visit').then(got => got.status === 200 ? got.text() : null).catch(() => null);
        if (said === null) return;
        answered = Math.max(answered, Number(said));
      }
    });
    await sleep(300 + 137 * round);
    await stop();
    await Promise.all(visits);
    start();
    await up();
    const count = Number(await text('/visit'));
    assert(count > answered && count <= answered + 9, `${answered} visits were answered, and the next is ${count}`);
    answered = count;
  }
  ok(`visits, over stops: ${answered}`);

  assert.equal((await get('/refused')).status, 502);
  assert.equal(await text('/there'), 'false', 'a file that could not be kept');
  answered = Number(await text('/visit'));
  ok('what could not be kept is not there, and the rest goes on');

  assert.equal(await text('/end'), 'it ends');
  await sleep(500);
  await up();
  assert.equal(Number(await text('/visit')), answered + 1);
  assert.match(log, /the program is over: it ended with 3/);
  ok('a program that ended starts anew');

  // Of a copy near whoever asks nothing is kept, nor is it the one that keeps files.
  await stop();
  configure({COPIES: 'near'});
  for (let i = 0; i < 2; i++) {
    start();
    await up();
    assert.deepEqual([await text('/visit'), await text('/visit')], ['1', '2']);
    await stop();
  }
  configure({COPIES: 'one'});
  start();
  await up();
  assert.equal(Number(await text('/visit')), answered + 2);
  ok('a copy near whoever asks');
} catch (error) {
  console.log(log.slice(-4000));
  throw error;
} finally {
  await stop();
  rmSync(folder, {recursive: true, force: true, maxRetries: 20, retryDelay: 200});
}
