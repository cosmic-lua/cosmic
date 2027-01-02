// Checks a page that has only what `cosmic pack --page DIR --app` writes, in a browser:
//
//   node core/wasm/page_check.mjs DIR BROWSER DRIVER
//
// BROWSER is `chrome`, `firefox` or `safari`, and DRIVER the program that drives it by WebDriver: chromedriver, geckodriver or safaridriver.
// It loads the page twice. Each time a web worker starts cosmic, checks a program, runs it, and reads what the page answers late; the second
// time the files of the first are still there, with an encrypted volume and keys (keys.mjs) that only their key opens. The page also
// makes the changes that cosmic finds between random pages (patch_check.mjs). In Chrome, which can stand in for the device that keeps passkeys,
// that key is from a passkey: made by the first load and asked for by the second. A browser that cannot pause a program (JSPI) fails. It prints
// how long each took.
//
// Then it ends a worker that writes to a disk (disk.mjs) at random moments, and holds the next one to what is there.
//
// Then it opens the app of that folder, and again with the server stopped; then a second version of it, which the next load is to show whole, and without the server too.

import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync, statSync} from 'node:fs';
import {createServer} from 'node:http';
import path from 'node:path';

const [dir, browser, driver] = process.argv.slice(2), MOST_MS = 120_000;
assert.ok(driver, 'usage: node core/wasm/page_check.mjs DIR BROWSER DRIVER');

const page = `<!DOCTYPE html><title>loads</title><script type=module>
import {askPasskey, createPasskey} from './passkey.mjs';
import {checkPatch} from './patch_check.mjs';
const worker = new Worker('worker.js', {type: 'module'}), over = said => { window.said = said; document.title = 'over'; };
worker.onmessage = async ({data}) => {
  if (data.steps && !data.patches?.startsWith("{")) data.error = data.patches; else try { if (data.patches) data.patched = await checkPatch(JSON.parse(data.patches)); } catch (error) { data.error = String(error); }
  delete data.patches; over(data);
};
worker.onerror = event => over({error: event.message || 'the worker did not start'});
const key = async () => {
  if (location.search !== '?passkey') return new Uint8Array(32).fill(9);
  const made = localStorage.made ? null : await createPasskey('page_check'), {key} = await askPasskey({id: made?.id});
  if (made && String(made.key) !== String(key)) throw new Error('the key that came with the new passkey is another one');
  localStorage.made = 'yes';
  return key;
};
try { worker.postMessage(await key()); } catch (error) { over({error: String(error)}); }
</script>`;

// Run in the page's worker, so all it needs is within it.
const work = async (program, patched, key) => {
  const {Host, PrivateFiles, loadProgram} = await import('./host.mjs');
  const decoder = new TextDecoder(), steps = [], began = performance.now();
  const {module, bytes} = await loadProgram('.');
  const files = await PrivateFiles.open('page_check', {key: new Uint8Array(32).fill(7), module, wait: 5000});
  steps.push({name: 'load', ms: performance.now() - began});
  const run = async (input, ...words) => {
    const start = performance.now();
    let text = '';
    const late = (url, stream) => { setTimeout(() => { stream.opened(); stream.push(new TextEncoder().encode('late')); stream.end(); }, 5); return {unsent: () => 0, close() {}, write() {}}; };
    const host = new Host({args: ['cosmic', '--database', '/cosmic.db', ...words], files: {'/cosmic.db': bytes, '/patch/patched.tl': new TextEncoder().encode(patched)}, env: {HOME: '/root', PWD: '/work', PATH: '/bin'},
      schemes: {late}, out: (_, bytes) => { text += decoder.decode(bytes); }});
    host.parents('/root/'); host.mount('/work', files);
    host.offer_socket('/late/word', 'late:word');
    host.stdin.opened(); host.stdin.push(input); host.stdin.end();
    const code = await host.run(module);
    steps.push({name: words[0].slice(0, 9), ms: performance.now() - start, code, text});
  };
  const none = new Uint8Array();
  await run(none, '-e', `print(Fs.read("/work/kept.tl") ~= nil and "kept" or "new") assert(Fs.write("/work/kept.tl", [==[${program}]==]))`);
  await run(none, 'check', 'kept.tl');
  await run(none, 'kept.tl');
  await run(none, '/patch/patched.tl');
  const {text: patches} = steps.at(-1); steps.at(-1).text = '';
  // A volume's file that is open with one key, then with another, and with none.
  const volume = `local Volume = require("cosmic.volume")
    local key = Fs.stdin:read(32)
    local opened, why = Volume.open("/work/home.db", { key = if type(key) == "string" then key else nil end })
    if opened == nil then print(why.message) return end
    local volume <close> = opened
    assert(volume:mount("/home"))
    assert(Fs.append("/home/note", "kept"))
    print(assert(Fs.read("/home/note")))
    local sealed = assert(Fs.read("/work/home.db"))
    print("plain on disk: " .. tostring(sealed:find("note", 1, true) ~= nil or sealed:find("SQLite", 1, true) ~= nil))`;
  await run(key, '-e', volume);
  await run(key.map(byte => byte ^ 1), '-e', volume);
  await run(none, '-e', volume);
  const {Keys} = await import('./keys.mjs'), open = key => Keys.open('keys', {module, cosmic: bytes, key, wait: 5000}), keys = await open(key), had = await keys.hosts();
  if (!had.length) await keys.add('api.example.com', 'sk-secret');
  const sent = await new Promise((done, fails) => keys.signed((_, {headers}) => done(headers.get('x-api-key')))('https://api.example.com/', {headers: {'x-api-key': 'key:api.example.com'}}).catch(fails));
  await keys.close();
  const unkeyed = await open();
  return {steps, patches, had, sent, unkeyed: await unkeyed.hosts().then(() => 'opened', error => error.message)};
};
const text = path => readFileSync(new URL(path, import.meta.url), 'utf8');
const script = `onmessage = ({data}) => (${work})(${JSON.stringify(text('../../internal/ci/testdata/wasm/cmd/kept/main.tl'))}, ${JSON.stringify(text('patch_check.tl'))}, data).then(said => postMessage(said), error => postMessage({error: String(error?.stack ?? error)}));`;

// A worker that has the disk, and the page that ends it again and again.
const has_disk = `onmessage = async ({data: program}) => { try {
  const {Host, loadProgram} = await import('./host.mjs'), {Disk} = await import('./disk.mjs'), {module, bytes} = await loadProgram('.');
  const host = new Host({args: ['cosmic', '--database', '/cosmic.db', '/work/disk.tl', 'disk', '1000000'], files: {'/cosmic.db': bytes, '/work/disk.tl': new TextEncoder().encode(program)}, env: {HOME: '/root', PWD: '/', PATH: '/bin'}, out: (_, bytes) => postMessage(new TextDecoder().decode(bytes))});
  host.parents('/root/'); host.mount('/disk', await Disk.open('disk', {wait: 10000}));
  host.stdin.opened(); host.stdin.end();
  postMessage('ended with ' + await host.run(module));
} catch (error) { postMessage('ended: ' + (error?.stack ?? error)); } };`;
const disks = `<!DOCTYPE html><title>disks</title><script type=module>
const program = ${JSON.stringify(text('../../internal/ci/testdata/wasm/cmd/page/main.tl'))}, found = [];
let last = 0;
for (let stop = 0; stop < 12 && !window.error; stop++) await new Promise(done => {
  const worker = new Worker('disk.js', {type: 'module'}), before = last;
  let said = '', had;
  worker.onmessage = ({data}) => {
    said += data;
    for (const [, n] of data.matchAll(/did (\\d+)\\n/g)) last = Number(n);
    if (had === undefined && (had = said.match(/had (\\d+)\\n/)?.[1])) {
      found.push(Number(had));
      if (Number(had) < before) window.error = 'stop ' + stop + ': ' + before + ' was written, and ' + had + ' is there';
      setTimeout(() => { worker.terminate(); done(); }, 20 + Math.random() * 200);
    }
    if (said.includes('ended')) { window.error ??= said.slice(0, 2000); done(); }
  };
  worker.onerror = event => { window.error = event.message || 'the worker did not start'; done(); };
  worker.postMessage(program);
});
window.said = {why: window.error ?? '', found, last};
document.title = 'over';
</script>`;

const types = {'.mjs': 'text/javascript', '.js': 'text/javascript', '.wasm': 'application/wasm', '.html': 'text/html', '.json': 'application/json', '.svg': 'image/svg+xml', '.webmanifest': 'application/manifest+json'};
const sum = bytes => createHash('sha256').update(bytes).digest('hex');
// The app of the folder, at `/app/`. Its second version has another title and the headers that shared memory takes.
const second = {on: false, files: {}, headers: {'cross-origin-opener-policy': 'same-origin', 'cross-origin-embedder-policy': 'require-corp', 'content-security-policy': `default-src 'self' blob: 'unsafe-inline' 'unsafe-eval'`}};
let asked = [];
const server = createServer((request, answer) => {
  if (request.url === '/' || request.url === '/?passkey') return answer.writeHead(200, {'content-type': 'text/html'}).end(page);
  if (request.url === '/disks') return answer.writeHead(200, {'content-type': 'text/html'}).end(disks);
  if (request.url === '/disk.js') return answer.writeHead(200, {'content-type': 'text/javascript'}).end(has_disk);
  if (request.url === '/worker.js') return answer.writeHead(200, {'content-type': 'text/javascript'}).end(script);
  if (request.url === '/patch_check.mjs') return answer.writeHead(200, {'content-type': 'text/javascript'}).end(text('patch_check.mjs'));
  const app = request.url.startsWith('/app/'), name = path.normalize(request.url.replace(/\?.*/, '').replace(/^\/app\//, '/').replace(/\/$/, '/index.html'));
  if (app) asked.push(name);
  if (app && second.on) for (const [header, value] of Object.entries(second.headers)) answer.setHeader(header, value);
  if (app && second.on && second.files[name]) return answer.writeHead(200, {'content-type': types[path.extname(name)]}).end(second.files[name]);
  const file = path.join(dir, name);
  if (!statSync(file, {throwIfNoEntry: false})?.isFile()) return answer.writeHead(404).end();
  answer.writeHead(200, {'content-type': types[path.extname(file)] ?? 'application/octet-stream'}).end(readFileSync(file));
});
const free = () => new Promise(done => { const one = createServer().listen(0, '127.0.0.1', () => { const {port} = one.address(); one.close(() => done(port)); }); });
const pause = ms => new Promise(done => setTimeout(done, ms));
await new Promise(done => server.listen(0, done));
const at = server.address().port, address = `http://localhost:${at}/`, port = await free(), child = spawn(driver, [`--port=${port}`], {stdio: 'ignore'});
let failed, session;
child.on('error', error => { failed = error; });
const ask = async (method, path, body) => {
  const answer = await fetch(`http://localhost:${port}${path}`, {method, headers: {'content-type': 'application/json'}, body: body && JSON.stringify(body), signal: AbortSignal.timeout(MOST_MS)});
  const {value} = await answer.json();
  if (value?.error) throw new Error(`${driver}: ${value.error}: ${value.message}`);
  return value;
};
try {
  for (let left = 100; ; left--) try { await ask('GET', '/status'); break; } catch (error) { if (failed || !left) throw failed ?? error; await pause(100); }
  const options = {chrome: {'goog:chromeOptions': {args: ['--headless=new', '--no-sandbox'], ...(process.env.CHROME ? {binary: process.env.CHROME} : {})}}, firefox: {'moz:firefoxOptions': {args: ['-headless']}}};
  const open_session = () => ask('POST', '/session', {capabilities: {alwaysMatch: {browserName: browser, ...options[browser]}}});
  // Safari's first start on a new machine can take longer than the 30 s that its driver waits.
  const {sessionId, capabilities} = await open_session().catch(error => { if (browser !== 'safari') throw error; console.log(`once more, after ${error.message}`); return open_session(); });
  session = sessionId;
  const read = script => ask('POST', `/session/${session}/execute/sync`, {script, args: []});
  console.log(`${capabilities.browserName} ${capabilities.browserVersion} on ${capabilities.platformName}`);
  if (browser === 'chrome') await ask('POST', `/session/${session}/webauthn/authenticator`, {protocol: 'ctap2_1', transport: 'internal', hasResidentKey: true,
    hasUserVerification: true, isUserVerified: true, extensions: ['prf']});
  for (const load of [1, 2]) {
    const until = Date.now() + MOST_MS;
    // At one address, or the browser may keep the first page, whose worker has the files.
    await ask('POST', `/session/${session}/url`, {url: address + (browser === 'chrome' ? '?passkey' : '')});
    while (await read('return document.title') !== 'over') { assert.ok(Date.now() < until, `load ${load} took over ${MOST_MS} ms`); await pause(50); }
    const {error, steps, patched, had, sent, unkeyed: refused} = await read('return window.said');
    assert.equal(error, undefined, `load ${load}: ${error}`);
    console.log(`load ${load}: ${steps.map(({name, ms}) => `${name} ${Math.round(ms)} ms`).join(', ')}`);
    const [, first, check, run, patch, opened, other, unkeyed] = steps;
    assert.deepEqual([first.code, first.text], [0, load === 1 ? 'new\n' : 'kept\n']);
    assert.equal(check.code, 0, check.text);
    assert.deepEqual([run.code, run.text], [0, `runs kept: ${load}\na child\nlate\n`]);
    assert.equal(patch.code, 0);
    assert.ok(patched > 2000, `${patched} changes of a page were made`);
    assert.deepEqual([opened.code, opened.text], [0, `${'kept'.repeat(load)}\nplain on disk: false\n`]);
    assert.match(other.text, /encrypted with another key/);
    assert.match(unkeyed.text, /encrypted, and no key was given/);
    assert.deepEqual([had, sent], [load === 1 ? [] : ['api.example.com'], 'sk-secret']);
    assert.match(refused, /encrypted, and no key was given/);
  }
  const until = async (script, what) => {
    for (const end = Date.now() + MOST_MS; !await read(`return ${script}`); await pause(50)) assert.ok(Date.now() < end, `${what} took over ${MOST_MS} ms: ${await read('return document.body?.innerText')}`);
  };
  {
    const began = Date.now();
    await ask('POST', `/session/${session}/url`, {url: `${address}disks`});
    await until(`document.title === 'over'`, 'the disk');
    const {why, found, last} = await read('return window.said');
    assert.equal(why, '', `the disk: ${why}`);
    assert.ok(last > found.length, `${last} writes over ${found.length} starts`);
    console.log(`a disk: ${last} writes over ${found.length} stops, ${Date.now() - began} ms`);
  }
  const stop = () => new Promise(done => { server.close(done); server.closeAllConnections(); }), start = () => new Promise(done => server.listen(at, done));
  // The program of the page runs, and a worker reads a part of it by a request that waits, as a program that needs one does.
  const works = async (what, name = '') => {
    const began = Date.now();
    await ask('POST', `/session/${session}/url`, {url: `${address}app/${name}?${sum(what)}`});
    await until(`document.querySelector('#said')?.textContent.includes('the program ended with 0')`, what);
    const ran = Date.now() - began;
    await read(`const script = "const request = new XMLHttpRequest(); try { request.open('GET', '${address}app/program/9.wasm', false); request.send(); postMessage(request.status); } catch (error) { postMessage(String(error)); }";
      new Worker(URL.createObjectURL(new Blob([script]))).onmessage = ({data}) => { window.part = data; }`);
    await until('window.part', `${what}: a part`);
    console.log(`${what}: ran in ${ran} ms`);
    assert.equal(await read('return window.part'), 200, `${what}: a part by a request that waits`);
    return read('return {title: document.title, isolated: crossOriginIsolated}');
  };
  const kept = async what => { await read('navigator.serviceWorker.ready.then(() => { window.kept = true; })'); await until('window.kept', what); };
  const {title} = await works('the app');
  await kept('to keep the app');
  await stop();
  assert.deepEqual(await works('the app without the server'), {title, isolated: false});
  assert.deepEqual(await works('the page at an address of its own, without the server', '~notes'), {title, isolated: false});
  // The page before goes first: what it still asks for as it goes, Firefox asks of the server and not of offline.js.
  await ask('POST', `/session/${session}/url`, {url: 'about:blank'});
  await start();
  asked = [];
  await works('the app with the server again');
  assert.deepEqual([...new Set(asked)].filter(name => name !== '/offline.js').sort(), ['/files.json', '/index.html'], 'a load asks for the list and the page alone');
  second.files['/index.html'] = readFileSync(`${dir}/index.html`, 'utf8').replace(/<title>.*<\/title>/, '<title>second</title>');
  const files = JSON.parse(readFileSync(`${dir}/files.json`, 'utf8'));
  // The last part, which this start does not read, has other bytes.
  const index = JSON.parse(readFileSync(`${dir}/program/index.json`, 'utf8')), last = index.digests.length - 1, old = index.digests[last];
  const part = `/program/${last}.wasm`, changed = readFileSync(dir + part).map(byte => byte ^ 1);
  second.files[part] = changed;
  second.files['/program/index.json'] = JSON.stringify({...index, digests: index.digests.with(last, sum(changed))});
  second.files['/files.json'] = JSON.stringify({...files, ...Object.fromEntries(Object.entries(second.files).map(([name, bytes]) => [name.slice(1), sum(bytes)]))});
  second.on = true;
  assert.deepEqual(await works('the second version'), {title: 'second', isolated: true});
  // Kept once the store has this version as a whole.
  await read(`(async () => { while (!(await (await caches.open((await caches.keys())[0])).match('${address}app/offline.js/whole').then(set => set.text())).includes('require-corp')) await new Promise(done => setTimeout(done, 50)); window.whole = true; })()`);
  await until('window.whole', 'to keep the second version');
  // A tab with the first version still gets its part, and nobody one that is not what was asked for.
  await read(`const got = query => fetch('${address}app${part}?' + query).then(answer => answer.arrayBuffer()).then(bytes => crypto.subtle.digest('SHA-256', bytes)).then(sum => new Uint8Array(sum).toHex(), () => 'none');
    Promise.all([got('${old}'), got('${sum(changed)}'), got('${'0'.repeat(64)}')]).then(all => { window.parts = all; })`);
  await until('window.parts', 'the parts of two versions');
  assert.deepEqual(await read('return window.parts'), [old, sum(changed), 'none']);
  await stop();
  assert.deepEqual(await works('the second version without the server'), {title: 'second', isolated: true});
  console.log('page_check: PASS');
} catch (error) {
  console.error(error);
  process.exitCode = 1;
} finally {
  if (session) await ask('DELETE', `/session/${session}`).catch(() => {});
  child.kill(); server.close(); server.closeAllConnections();
}
