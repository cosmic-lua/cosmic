// Tests the store in Cloudflare's own runtime on this machine: node desktop/store/test.mjs WRANGLER, where WRANGLER is the program.
import assert from 'assert'; import fs from 'fs'; import os from 'os'; import path from 'path'; import {spawn} from 'child_process';
import {createHash, generateKeyPairSync, randomBytes, sign} from 'crypto';
const PORT = 8788, HOST = `localhost:${PORT}`, here = path.dirname(new URL(import.meta.url).pathname);
const hash = bytes => createHash('sha256').update(bytes).digest('hex'), invite = 'an invite of the test';

const dir = fs.mkdtempSync(os.tmpdir() + '/cosmic-store-');
fs.copyFileSync(`${here}/wrangler.json`, `${dir}/wrangler.json`);
// Less room and less time than there is, so that both end here.
let code = fs.readFileSync(`${here}/server.js`, 'utf8');
for (const [is, here] of [['door: 40, bytes: 200e6', 'door: 2, bytes: 3 << 19'], ['UNUSED_MS = 7 * DAY_MS, PAGE = 100', 'UNUSED_MS = 5000, PAGE = 2'], ['SAID_DAY = 10, SAID_MOST = 200', 'SAID_DAY = 2, SAID_MOST = 3'], ['ASKED_MS = 30 * DAY_MS', 'ASKED_MS = 4000'], ['ASKED_MOST = 50', 'ASKED_MOST = 2']]) { assert(code.includes(is), is); code = code.replace(is, here); }
fs.writeFileSync(`${dir}/server.js`, code);
fs.writeFileSync(`${dir}/.dev.vars`, `OWNER=${hash(invite)}\n`);
const server = spawn(process.argv[2] ?? 'wrangler', ['dev', '--port', PORT], {cwd: dir, detached: true, env: {...process.env, WRANGLER_SEND_METRICS: 'false', CI: '1'}});
let log = ''; for (const out of [server.stdout, server.stderr]) out.on('data', text => { log += text; });
const over = why => { try { process.kill(-server.pid); } catch { /* It ended. */ } fs.rmSync(dir, {recursive: true, force: true, maxRetries: 20, retryDelay: 200}); if (why) { console.log(log.slice(-3000)); console.error(why); } process.exit(why ? 1 : 0); };

const pair = () => { const {privateKey, publicKey} = generateKeyPairSync('ed25519'); return {privateKey, name: Buffer.from(publicKey.export({format: 'jwk'}).x, 'base64url').toString('hex')}; };
/** Asks the box of `by`, signed, with what `more` changes in that. */
async function ask(by, method, at = '', body, {time = Date.now(), host = HOST, key = by.privateKey, sent = body, ...headers} = {}) {
  const raw = value => value === undefined || value instanceof Uint8Array ? value ?? Buffer.alloc(0) : Buffer.from(JSON.stringify(value));
  const where = `/1/${by.name}${at}`, name = hash(raw(body)), signature = sign(null, Buffer.from(`cosmic store 1\n${host}\n${method}\n${where}\n${time}\n${name}\n`), key).toString('hex');
  const got = await fetch(`http://${HOST}${where}`, {method, headers: {authorization: `Cosmic ${time} ${name} ${signature}`, ...headers}, body: sent === undefined ? undefined : raw(sent)});
  const bytes = Buffer.from(await got.arrayBuffer());
  return {status: got.status, headers: got.headers, bytes, said: /json/.test(got.headers.get('content-type')) ? JSON.parse(bytes) : null};
}
const put = async (by, bytes) => { const got = await ask(by, 'PUT', '/piece/' + hash(bytes), bytes); return got.status < 300 ? hash(bytes) : got; };
const is = (got, status, name) => { assert.equal(got.status, status, `${name}: ${got.status} ${got.bytes}`); console.log('ok   ' + name); return got; };

try {
  for (let i = 0; !await fetch(`http://${HOST}/`).then(() => true, () => false); i++) { if (i > 150) throw new Error('the server does not start'); await new Promise(done => setTimeout(done, 200)); }
  const mine = pair(), other = pair(), door = pair(), make = (by, kind, more) => ask(by, 'POST', '', {invite, kind, ...more});
  // Who may ask.
  is(await ask(mine, 'GET'), 404, 'no box, and the right key: there is none');
  is(await ask(mine, 'GET', '', undefined, {key: other.privateKey}), 401, 'the key of another');
  is(await ask(mine, 'GET', '', undefined, {host: 'elsewhere.example'}), 401, 'signed for another server');
  assert(Math.abs(is(await ask(mine, 'GET', '', undefined, {time: Date.now() - 400_000}), 401, 'signed long ago').said.now - Date.now()) < 5000);
  is(await fetch(`http://${HOST}/1/${mine.name}`).then(async got => ({status: got.status, bytes: await got.text()})), 401, 'not signed');
  is(await ask(mine, 'POST', '', {invite: 'no', kind: 'desk'}), 403, 'no invite');
  is(await ask(mine, 'POST', '', {invite: 'constructor', kind: 'desk'}), 403, 'no name of an object either');
  is(await ask(mine, 'POST', '', {invite, kind: 'desk'}, {sent: {invite, kind: 'door'}}), 400, 'another body than was signed');
  // Boxes.
  // One key is one box, of one kind, also where both are asked for at once.
  const both = (await Promise.all([make(mine, 'desk'), make(mine, 'desk'), make(mine, 'door')])).map(({status}) => status); assert.equal(both.filter(status => status === 201).length, 1, both.join()); assert.equal(is(await ask(mine, 'GET'), 200, 'a desk').said.kind, 'desk');
  is(await make(mine, 'desk'), 409, 'once');
  is(await make(other, 'desk'), 403, 'and no other with that invite');
  // Invites, by the owner alone.
  const add = (name, code, by = mine) => ask(by, 'PUT', '/invite/' + name, {hash: hash(code)}), about = async name => is(await ask(mine, 'GET', '/invite/' + name), 200, 'what came of ' + name).said;
  const sam = pair(), sams = pair(), other_door = pair();
  is(await add('sam', 'code of sam', other), 403, 'one with no box invites nobody'); is(await ask(other, 'GET', '/invites'), 403, 'and sees no list'); is(await ask(mine, 'GET', '/invite/sam'), 404, 'there is no sam');
  is(await add('sam', 'first code'), 201, 'an invite'); is(await add('sam', 'first code'), 201, 'the same again'); is(await add('kim', 'first code'), 409, 'one code, one name'); is(await add('kim', invite), 409, 'nor the owner\'s own');
  assert.equal(is(await add('sam', 'code of sam'), 201, 'another in its place').said.replaced, true); is(await make(pair(), 'door', {invite: 'code of sam'}), 403, 'no door with no desk'); is(await make(sam, 'desk', {invite: 'first code'}), 403, 'which ends that'); assert.equal((await about('sam')).made, false);
  is(await make(sam, 'desk', {invite: 'code of sam'}), 201, 'a desk of sam'); is(await make(pair(), 'desk', {invite: 'code of sam'}), 403, 'one alone'); is(await make(sams, 'door', {invite: 'code of sam'}), 201, 'with a door');
  assert.equal((await about('sam')).desk, null); is(await ask(sam, 'PUT', '/1', {pieces: [await put(sam, randomBytes(500))]}), 201, 'sam saves'); assert.equal((await about('sam')).desk.size, 500);
  for (const [method, at, body] of [['GET', '/invites'], ['PUT', '/invite/x', {hash: hash('x')}], ['DELETE', '/invite/sam'], ['GET', '/invite/sam']]) is(await ask(sam, method, at, body), 403, `sam is no owner: ${method} ${at}`);
  is(await ask(mine, 'PUT', '/invite/Sam', {hash: hash('x')}), 404, 'no such name'); is(await ask(mine, 'PUT', '/invite/x', {hash: 'x'}), 400, 'no hash'); is(await ask(mine, 'POST', '/invites', {}), 405, 'no such request');
  // Feedback, which the owner alone reads.
  const mine_said = async () => is(await ask(mine, 'GET', '/feedback'), 200, 'what waits').said, half = 'ab'.repeat(1184), note = randomBytes(300);
  is(await ask(sams, 'GET', '/feedback'), 403, 'a door has no feedback'); is(await ask(other, 'POST', '/feedback', note), 403, 'nor who has no box'); is(await ask(sam, 'PUT', '/feedback', {key: half}), 403, 'sam is not who hears it');
  is(await ask(mine, 'PUT', '/feedback', {key: 'ab'}), 400, 'no key'); is(await ask(mine, 'PUT', '/feedback', {key: half}), 201, 'the owner hears'); assert.deepEqual(Object.keys(is(await ask(sam, 'GET', '/feedback'), 200, 'sam gets the key').said), ['now', 'owner', 'key']);
  is(await ask(sam, 'POST', '/feedback', note), 201, 'sam says'); is(await ask(sam, 'POST', '/feedback', note), 201, 'twice'); is(await ask(sam, 'POST', '/feedback', note), 403, 'and no more today'); is(await ask(sam, 'POST', '/feedback', new Uint8Array(0)), 403, 'nothing at all');
  assert.deepEqual((await mine_said()).feedback.map(({number, name, size}) => [number, name, size]), [[1, 'sam', 300], [2, 'sam', 300]]); assert(note.equals(is(await ask(mine, 'GET', '/feedback/1'), 200, 'read').bytes));
  for (const method of ['GET', 'DELETE']) is(await ask(sam, method, '/feedback/1'), 403, `not by sam: ${method}`);
  is(await ask(mine, 'DELETE', '/feedback'), 405, 'no such request'); is(await ask(mine, 'DELETE', '/feedback/1'), 200, 'done'); is(await ask(mine, 'DELETE', '/feedback/1'), 404, 'once'); is(await ask(mine, 'GET', '/feedback/1'), 404, 'it is gone'); is(await ask(sam, 'POST', '/feedback', note), 403, 'a day is a day');
  is(await ask(mine, 'POST', '/feedback', note), 201, 'the owner too'); is(await ask(mine, 'POST', '/feedback', note), 201, 'as often'); is(await add('ned', 'code of ned'), 201, 'one more'); const ned = pair(); await make(ned, 'desk', {invite: 'code of ned'}); is(await ask(ned, 'POST', '/feedback', note), 403, 'no more than may wait'); is(await ask(mine, 'DELETE', '/invite/ned'), 200, 'ned goes');
  is(await add('sam', 'a third'), 409, 'sam\'s is in use'); for (const name of ['ann', 'zoe']) await add(name, 'code of ' + name);
  const first = is(await ask(mine, 'GET', '/invites'), 200, 'the list').said, rest = is(await ask(mine, 'GET', '/invites/' + first.invites.at(-1).name), 200, 'and on').said;
  assert.deepEqual([first, rest].map(({invites, more}) => [invites.map(({name}) => name).join(), more]), [['ann,sam', true], ['zoe', false]]); assert(!JSON.stringify(first).includes(sam.name));
  is(await ask(mine, 'DELETE', '/invite/sam'), 200, 'sam\'s ends'); is(await ask(sam, 'GET'), 410, 'with the desk'); is(await ask(sam, 'POST', '/feedback', note), 410, 'which says nothing more'); assert.equal((await mine_said()).feedback[0].name, 'sam'); is(await ask(sams, 'GET'), 410, 'and the door'); is(await ask(mine, 'DELETE', '/invite/sam'), 404, 'once'); is(await make(pair(), 'desk', {invite: 'code of sam'}), 403, 'and makes no more');
  is(await add('sam', 'a third'), 201, 'the name is free again');
  await new Promise(done => setTimeout(done, 5200)); is(await make(pair(), 'desk', {invite: 'code of zoe'}), 403, 'one that waited too long'); is(await add('zoe', 'code of zoe, two'), 201, 'a new one for zoe'); is(await make(other_door, 'desk', {invite: 'code of zoe, two'}), 201, 'which serves');
  await new Promise(done => setTimeout(done, 5200)); is(await make(pair(), 'door', {invite: 'code of zoe, two'}), 201, 'its doors go on'); is(await ask(other_door, 'DELETE'), 200, 'zoe leaves'); is(await make(pair(), 'desk', {invite: 'code of zoe, two'}), 403, 'and the old link makes no other desk');
  // An end that is asked for twice at once, and beside a box that is being made, leaves none.
  await add('max', 'code of max'); const late = pair(), all = await Promise.all([make(late, 'desk', {invite: 'code of max'}), ask(mine, 'DELETE', '/invite/max'), ask(mine, 'DELETE', '/invite/max')]);
  assert(all.slice(1).some(({status}) => status === 200)); assert([404, 410].includes((await ask(late, 'GET')).status), 'a desk that no list has'); console.log('ok   an end beside a beginning');
  is(await make(door, 'door'), 201, 'a door');
  is(await make(pair(), 'door'), 201, 'a second'); is(await make(pair(), 'door'), 403, 'and no third');
  // What it holds.
  const [a, b, c, d] = [1 << 20, 1 << 19, 1000, 1 << 20].map(size => randomBytes(size)), [A, B, C] = [await put(mine, a), await put(mine, b), await put(mine, c)];
  is(await ask(mine, 'PUT', '/2', {pieces: [A]}), 409, 'the second is not the first');
  is(await ask(mine, 'PUT', '/1', {pieces: [A, hash(d)]}), 400, 'a piece that is not there');
  is(await ask(mine, 'PUT', '/1', {pieces: [A, B]}), 201, 'the first'); is(await ask(mine, 'PUT', '/1', {pieces: [A, B]}), 200, 'the same again, its answer lost');
  assert.equal(is(await ask(mine, 'PUT', '/1', {pieces: [A]}), 409, 'another first').said.number, 1);
  is(await ask(mine, 'GET', '/piece/' + C), 404, 'what nothing holds is gone');
  const got = await ask(mine, 'GET'); assert.deepEqual(got.said.held.map(({number, size, pieces}) => ({number, size, pieces})), [{number: 1, size: 3 << 19, pieces: [A, B]}]); assert(a.equals((await ask(mine, 'GET', '/piece/' + A)).bytes)); console.log('ok   it comes back');
  await put(mine, c); is(await ask(mine, 'PUT', '/2', {pieces: [B, C]}), 201, 'the second');
  assert(a.equals(is(await ask(mine, 'GET', '/piece/' + A), 200, 'the one before stays').bytes));
  is(await ask(mine, 'PUT', '/3', {pieces: [C]}), 201, 'the third'); is(await ask(mine, 'GET', '/piece/' + A), 404, 'the first is gone');
  is(await ask(other, 'GET', '/piece/' + C), 404, 'nothing of it for another');
  is(await ask(mine, 'PUT', '/4', {pieces: [await put(mine, a), await put(mine, d)]}), 413, 'more than the box may hold');
  is(await ask(mine, 'PUT', '/piece/' + hash(c), b), 400, 'a piece under another name'); is(await ask(mine, 'PUT', '/piece/' + hash(Buffer.alloc((1 << 20) + 1)), Buffer.alloc((1 << 20) + 1)), 413, 'a piece too large');
  let last; for (let i = 0; i < 5 && typeof (last = await put(mine, randomBytes(1 << 20))) === 'string'; i++); is(last, 413, 'nor does it take in without end');
  assert.equal((await put(door, randomBytes(4097 * 3))).status, 413); await put(door, c); is(await ask(door, 'PUT', '/1', {pieces: [C]}), 201, 'a door holds little');
  // Two at once: one of them wins.
  await put(door, b.subarray(0, 50)); await put(door, b.subarray(0, 60));
  assert.deepEqual((await Promise.all([50, 60].map(size => ask(door, 'PUT', '/2', {pieces: [hash(b.subarray(0, size))]})))).map(({status}) => status).sort(), [201, 409]); console.log('ok   of two at once, one');
  // The end of it.
  is(await ask(mine, 'DELETE'), 200, 'deleted'); is(await ask(mine, 'GET', '/invites'), 403, 'who has no desk is no owner'); is(await ask(mine, 'GET'), 410, 'all of it'); is(await ask(mine, 'GET', '/piece/' + C), 410, 'its pieces too'); is(await ask(mine, 'PUT', '/piece/' + C, c), 410, 'and takes no more');
  is(await ask(mine, 'DELETE'), 200, 'twice'); is(await make(mine, 'desk'), 409, 'that key makes no other');
  is(await make(other, 'desk'), 201, 'and the invite may make another'); is(await ask(other, 'GET', '/invites'), 200, 'the owner\'s now'); is(await make(pair(), 'desk'), 403, 'one');
  // Many small writes, which cost as much as large ones.
  let writes = 0; for (; writes < 200; writes += 20) if ((await Promise.all(Array.from({length: 20}, () => ask(door, 'PUT', '/piece/' + C, c)))).some(({status, said}) => status === 429 && said.wait > 60)) break;
  assert(writes < 120, 'writes without end'); console.log('ok   so many writes in a day');
  // Who asks for an invite.
  const asker = pair(), asking = (by, code, words = randomBytes(100)) => ask(by, 'POST', '/ask', Buffer.concat([Buffer.from(hash(code)), words])), answer = async by => { const {key, waits, yes} = is(await ask(by, 'GET', '/ask'), 200, 'an answer').said; return [key, waits, yes]; };
  is(await ask(other, 'PUT', '/feedback', {key: half}), 201, 'this owner hears'); for (const {number} of is(await ask(other, 'GET', '/feedback'), 200, 'what waits').said.feedback) is(await ask(other, 'DELETE', '/feedback/' + number), 200, 'done');
  assert.deepEqual(await answer(asker), [half, false, false]); is(await asking(asker, 'made here'), 201, 'asked'); is(await asking(asker, 'made here'), 201, 'the same again'); assert.deepEqual(await answer(asker), [half, true, false]); assert.deepEqual(await answer(pair()), [half, false, false]);
  is(await ask(asker, 'POST', '/ask', Buffer.from(hash('x'))), 400, 'no words'); is(await ask(asker, 'POST', '/ask', Buffer.alloc(100, 'x')), 400, 'no hash'); is(await asking(asker, 'x', randomBytes(17 << 10)), 400, 'too many words'); is(await ask(asker, 'DELETE', '/ask'), 405, 'no such request');
  const [{number, asks}, ...more_asks] = is(await ask(other, 'GET', '/feedback'), 200, 'the owner sees one').said.feedback; assert(asks && !more_asks.length); is(await make(asker, 'desk', {invite: 'made here'}), 403, 'no invite yet');
  is(await ask(asker, 'PUT', '/feedback/' + number, {name: 'mia'}), 403, 'nobody says yes to himself'); is(await ask(other, 'PUT', '/feedback/' + number, {name: 'Mia'}), 400, 'no name'); is(await ask(other, 'PUT', '/feedback/9999', {name: 'mia'}), 409, 'nobody there');
  is(await ask(other, 'PUT', '/feedback/' + number, {name: 'mia'}), 201, 'yes'); is(await ask(other, 'PUT', '/feedback/' + number, {name: 'mia'}), 201, 'the same again'); assert.deepEqual(await answer(asker), [half, false, true]); assert.equal(is(await ask(other, 'GET', '/feedback'), 200, 'nobody waits').said.feedback.length, 0);
  const mia = pair(); is(await make(mia, 'desk', {invite: 'made here'}), 201, 'a desk of mia'); const two = [pair(), pair()]; for (const [i, by] of two.entries()) is(await asking(by, 'two' + i), 201, 'more ask');
  is(await asking(pair(), 'y'), 403, 'no more than may wait'); const [no] = is(await ask(other, 'GET', '/feedback'), 200, 'two').said.feedback; is(await ask(other, 'PUT', '/feedback/' + no.number, {name: 'mia'}), 409, 'a name in use'); is(await ask(other, 'PUT', '/invite/link', {hash: hash('a link')}), 201, 'a link'); is(await ask(other, 'PUT', '/feedback/' + no.number, {name: 'link'}), 409, 'no link is replaced'); is(await ask(other, 'PUT', '/feedback/' + number, {name: 'mia-2'}), 409, 'invited already'); is(await ask(other, 'DELETE', '/feedback/' + no.number), 200, 'no'); assert.deepEqual(await answer(two[0]), [half, false, false]);
  is(await ask(other, 'PUT', '/feedback/' + no.number, {name: 'late'}), 409, 'a no is a no'); is(await asking(pair(), 'z'), 201, 'room for one'); is(await ask(other, 'DELETE', '/feedback/' + (no.number + 1)), 200, 'no'); assert.match(is(await asking(pair(), 'zz'), 403, 'often enough from one network').said.why, /network/);
  assert.equal(is(await ask(other, 'GET', '/feedback'), 200, 'one waits').said.feedback.length, 1); await new Promise(done => setTimeout(done, 4100)); assert.deepEqual(await answer(asker), [half, false, false]); assert.equal(is(await ask(other, 'GET', '/feedback'), 200, 'none waits for ever').said.feedback.length, 0); is(await asking(two[0], 'two0'), 201, 'and one asks again'); assert.deepEqual(await answer(two[0]), [half, true, false]);
  // Pages.
  assert.equal((await ask(other, 'GET', '', undefined, {origin: 'https://use.cosmic.as'})).headers.get('access-control-allow-origin'), 'https://use.cosmic.as'); assert.equal((await ask(other, 'GET', '', undefined, {origin: 'https://use.cosmic.as.example'})).headers.get('access-control-allow-origin'), null); console.log('ok   for the desktop\'s page alone');
  const owns = pair(); is(await ask(other, 'DELETE'), 200, 'the owner goes'); assert.deepEqual(await answer(two[0]), [null, false, false]); is(await asking(two[1], 'late'), 403, 'nobody to ask'); is(await make(owns, 'desk'), 201, 'and comes again'); assert.deepEqual(is(await ask(owns, 'GET', '/feedback'), 200, 'with nothing that it cannot open').said.feedback, []);
  over();
} catch (error) { over(error); }
