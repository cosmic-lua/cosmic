// Checks a page that has only what `cosmic pack --page DIR` writes, in a browser:
//
//   node core/wasm/page_check.mjs DIR BROWSER DRIVER
//
// BROWSER is `chrome`, `firefox` or `safari`, and DRIVER the program that drives it by WebDriver: chromedriver, geckodriver or safaridriver.
// It loads the page twice. Each time a web worker starts cosmic, checks a program, runs it, and reads what the page answers late; the second
// time the files of the first are still there, with an encrypted volume and a file of keys (keys.mjs) that only their key opens. The page also
// makes the changes that cosmic finds between random pages (patch_check.mjs). In Chrome, which can stand in for the device that keeps passkeys,
// that key is from a passkey: made by the first load and asked for by the second. A browser that cannot pause a program (JSPI) fails. It prints
// how long each took.

import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {readFileSync, statSync} from 'node:fs';
import {createServer} from 'node:http';
import path from 'node:path';

const [dir, browser, driver] = process.argv.slice(2), MOST_MS = 120_000;
assert.ok(driver, 'usage: node core/wasm/page_check.mjs DIR BROWSER DRIVER');

const page = `<!DOCTYPE html><title>loads</title><script type=module>
import {askPasskey, makePasskey} from './passkey.mjs';
import {checkPatch} from './patch_check.mjs';
const worker = new Worker('worker.js', {type: 'module'}), over = said => { window.said = said; document.title = 'over'; };
worker.onmessage = async ({data}) => {
  if (data.steps && !data.patches?.startsWith("{")) data.error = data.patches; else try { if (data.patches) data.patched = await checkPatch(JSON.parse(data.patches)); } catch (error) { data.error = String(error); }
  delete data.patches; over(data);
};
worker.onerror = event => over({error: event.message || 'the worker did not start'});
const key = async () => {
  if (location.search !== '?passkey') return new Uint8Array(32).fill(9);
  const {key} = await (localStorage.made ? askPasskey() : makePasskey('page_check'));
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
    host.offer('/late/word', 'late:word');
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
  const {Keys} = await import('./keys.mjs'), keys = await Keys.open('keys', {key}), had = keys.hosts();
  await keys.keep('api.example.com', 'sk-secret');
  return {steps, patches, had, unkeyed: await Keys.open('keys').then(() => 'opened', error => error.message)};
};
const text = path => readFileSync(new URL(path, import.meta.url), 'utf8');
const script = `onmessage = ({data}) => (${work})(${JSON.stringify(text('../../internal/ci/testdata/wasm/cmd/kept/main.tl'))}, ${JSON.stringify(text('patch_check.tl'))}, data).then(said => postMessage(said), error => postMessage({error: String(error?.stack ?? error)}));`;

const types = {'.mjs': 'text/javascript', '.wasm': 'application/wasm'};
const server = createServer((request, answer) => {
  if (request.url === '/' || request.url === '/?passkey') return answer.writeHead(200, {'content-type': 'text/html'}).end(page);
  if (request.url === '/worker.js') return answer.writeHead(200, {'content-type': 'text/javascript'}).end(script);
  if (request.url === '/patch_check.mjs') return answer.writeHead(200, {'content-type': 'text/javascript'}).end(text('patch_check.mjs'));
  const file = path.join(dir, path.normalize(request.url));
  if (!statSync(file, {throwIfNoEntry: false})?.isFile()) return answer.writeHead(404).end();
  answer.writeHead(200, {'content-type': types[path.extname(file)] ?? 'application/octet-stream'}).end(readFileSync(file));
});
const free = () => new Promise(done => { const one = createServer().listen(0, '127.0.0.1', () => { const {port} = one.address(); one.close(() => done(port)); }); });
const pause = ms => new Promise(done => setTimeout(done, ms));
await new Promise(done => server.listen(0, done));
const address = `http://localhost:${server.address().port}/`, port = await free(), child = spawn(driver, [`--port=${port}`], {stdio: 'ignore'});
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
  const {sessionId, capabilities} = await ask('POST', '/session', {capabilities: {alwaysMatch: {browserName: browser, ...options[browser]}}});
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
    const {error, steps, patched, had, unkeyed: refused} = await read('return window.said');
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
    assert.deepEqual([had, refused], [load === 1 ? [] : ['api.example.com'], 'keys is encrypted, and no key was given']);
  }
  console.log('page_check: PASS');
} catch (error) {
  console.error(error);
  process.exitCode = 1;
} finally {
  if (session) await ask('DELETE', `/session/${session}`).catch(() => {});
  child.kill(); server.close(); server.closeAllConnections();
}
