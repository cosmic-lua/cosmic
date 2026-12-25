// Keeps desktops that their owners sealed: boxes of numbered contents, each with a public key for its name.
//
// It can open none of what it holds. Who has a box's private key may read, write and delete it, and no one else learns that it is
// there. `desk` boxes hold a desktop; `door` boxes hold, sealed by a passkey, the key of one. To make a box takes an invite.
//
//   POST   /1/KEY              {"invite", "kind"}: makes the box
//   GET    /1/KEY              the number, time and pieces of what it holds now, and of what it held before
//   PUT    /1/KEY/piece/HASH   takes a piece, named by its SHA-256
//   GET    /1/KEY/piece/HASH
//   PUT    /1/KEY/NUMBER       {"pieces": [HASH]}: these are now what it holds, where NUMBER is the next one
//   DELETE /1/KEY              forgets all of it, and KEY makes no other box
//
// Every request says `Authorization: Cosmic TIME HASH SIGNATURE`: milliseconds since 1970, the SHA-256 of the body, and the Ed25519
// signature by KEY of the text that `signed` makes. All but the time is in hex.
import {DurableObject} from 'cloudflare:workers';

const PIECE_MOST = 1 << 20, ASK_MOST = 64 << 10, DOOR_MOST = 4096, SKEW_MS = 300_000, DAY_MS = 86_400_000;
/** The most pieces in one content. */
const PIECES_MOST = 512;
/** What a box may write in a day: so many times, and so many times its size. All boxes share what the account may write and read in one. */
const WRITES_MOST = {desk: 6000, door: 100}, DAY_TIMES = 16;
/** The most boxes that an invite makes in all, those that are gone among them. */
const MADE_MOST = 100;
const ORIGINS = /^(https:\/\/(use\.cosmic\.as|cosmic-desktop\.cosmic-as\.workers\.dev)|http:\/\/localhost:\d+)$/;

const encoder = new TextEncoder();
const hex = bytes => Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
const unhex = text => Uint8Array.from(text.match(/../g), pair => parseInt(pair, 16));
const sha256 = async bytes => hex(await crypto.subtle.digest('SHA-256', bytes));
const say = (status, value) => Response.json(value, {status});
const refuse = (status, why, more) => say(status, {why, ...more});

/** What a request signs. The host is in it, so that no other server can use it here. */
const signed = (host, method, path, time, hash) => encoder.encode(`cosmic store 1\n${host}\n${method}\n${path}\n${time}\n${hash}\n`);

export default {
  async fetch(request, env) {
    const origin = request.headers.get('origin'), cors = ORIGINS.test(origin ?? '') ? {'access-control-allow-origin': origin, vary: 'origin'} : {};
    const answer = request.method === 'OPTIONS'
      ? new Response(null, {status: 204, headers: {'access-control-allow-methods': 'GET, POST, PUT, DELETE', 'access-control-allow-headers': 'authorization, content-type', 'access-control-max-age': '86400'}})
      // An object that was stopped, or that the day has no more room for.
      : await ask(request, env).catch(error => { console.error(error); return refuse(503, 'the store does not answer now'); });
    const out = new Response(answer.body, answer);
    for (const [name, value] of Object.entries({...cors, 'cache-control': 'no-store', 'x-content-type-options': 'nosniff'})) out.headers.set(name, value);
    return out;
  },
};

/** Every invite is a secret of the Worker, `INVITE_` and a name: {"hash", "desk", "door", "bytes"}. */
const invites = env => Object.keys(env).filter(name => name.startsWith('INVITE_')).flatMap(name => {
  try {
    const {hash, ...most} = JSON.parse(env[name]);
    if (/^[0-9a-f]{64}$/.test(hash) && ['desk', 'door', 'bytes'].every(what => Number.isSafeInteger(most[what]))) return [{hash, ...most}];
  } catch { /* The error quotes the secret. */ }
  console.error(`${name} is no invite`);
  return [];
});

/** Lets through what the box's own key signed: nothing else reaches a box. The body is read here, as a box that waits for one costs. */
async function ask(request, env) {
  const {method, headers} = request;
  if (!(await env.LIMIT.limit({key: headers.get('cf-connecting-ip') ?? ''})).success) return refuse(429, 'too many requests', {wait: 60});
  const {pathname, search, host} = new URL(request.url);
  const [, key, what, number] = /^\/1\/([0-9a-f]{64})(?:\/(?:piece\/([0-9a-f]{64})|([1-9][0-9]{0,14})))?$/.exec(pathname) ?? [];
  if (!key || search) return refuse(404, 'no such address');
  const [, time, hash, signature] = /^Cosmic ([0-9]{13}) ([0-9a-f]{64}) ([0-9a-f]{128})$/.exec(headers.get('authorization') ?? '') ?? [];
  if (!time) return refuse(401, 'the request is not signed');
  let right = false;
  try {
    right = await crypto.subtle.verify('Ed25519', await crypto.subtle.importKey('raw', unhex(key), 'Ed25519', false, ['verify']), unhex(signature), signed(host, method, pathname, time, hash));
  } catch { /* KEY is no key. */ }
  if (!right) return refuse(401, 'the signature is not that of this box');
  // The device's clock may be wrong: it learns what time it is here.
  if (Math.abs(Date.now() - Number(time)) > SKEW_MS) return refuse(401, 'the request is of another time', {now: Date.now()});

  const box = env.BOX.get(env.BOX.idFromName(key));
  if (method === 'GET') return what ? box.give(what) : number ? refuse(405, 'no such request') : box.tell();
  if (method === 'DELETE' && !what && !number) return box.end(key);
  if (!(method === 'PUT' ? what || number : method === 'POST' && !what && !number)) return refuse(405, 'no such request');
  const length = headers.get('content-length'), most = what ? PIECE_MOST : ASK_MOST;
  if (!length) return refuse(411, 'say how long the body is');
  if (Number(length) > most) return refuse(413, 'the request is too large');
  const bytes = await request.arrayBuffer();
  if (bytes.byteLength > most) return refuse(413, 'the request is too large');
  if (what) return what === hash ? box.take(what, bytes) : refuse(400, 'the piece has another name than its hash');
  if (await sha256(bytes) !== hash) return refuse(400, 'the body is not the one that was signed');
  let said;
  try { said = JSON.parse(new TextDecoder().decode(bytes)); } catch { return refuse(400, 'the body is no JSON'); }
  if (number) return box.hold(Number(number), said?.pieces);
  const {invite, kind} = said ?? {};
  if (typeof invite !== 'string' || (kind !== 'desk' && kind !== 'door')) return refuse(400, 'say the invite, and desk or door');
  const by = await sha256(encoder.encode(invite)), allows = invites(env).find(one => one.hash === by);
  if (!allows) return refuse(403, 'no such invite');
  return box.make(key, kind, by, allows[kind], kind === 'door' ? DOOR_MOST : allows.bytes);
}

/** One box. What it checks and what it then writes are never apart: nothing is awaited between them. */
export class Box extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
  }
  rows(text, ...values) { return this.sql.exec(text, ...values).toArray(); }
  /** What the box is, or undefined where there is none. Asking makes no table, as anyone may ask for a key of their own. */
  about() { return this.rows("SELECT 1 FROM sqlite_master WHERE name = 'box'").length ? this.rows('SELECT * FROM box')[0] : undefined; }
  /** Why there is no box to ask, or undefined. */
  none(box) { return !box ? refuse(404, 'no such box') : box.gone ? refuse(410, 'the box was deleted') : undefined; }
  /** What it holds now, and before that, newest first. */
  held() { return this.rows('SELECT number, at, size, pieces FROM held ORDER BY number DESC').map(row => ({...row, pieces: JSON.parse(row.pieces)})); }

  tell() {
    const box = this.about();
    return this.none(box) ?? say(200, {kind: box.kind, most: box.most, held: this.held()});
  }

  give(name) {
    const none = this.none(this.about());
    if (none) return none;
    const [piece] = this.rows('SELECT body FROM piece WHERE hash = ?', name);
    return piece ? new Response(piece.body, {headers: {'content-type': 'application/octet-stream'}}) : refuse(404, 'no such piece');
  }

  /** Where this is cut off, the invite has counted a box that is not there: asking again with the same key makes it. */
  async make(key, kind, invite, count, most) {
    if (this.about()) return refuse(409, 'that key has or had a box');
    const why = await this.env.INVITE.get(this.env.INVITE.idFromName(invite)).take(key, kind, count);
    if (why) return refuse(403, why);
    if (this.about()) return refuse(409, 'that key has or had a box');
    this.table({kind, invite, most, gone: 0});
    return say(201, {});
  }
  table({kind, invite, most, gone}) {
    this.ctx.storage.transactionSync(() => {
      // `size` is that of all pieces; `gone` is 1 while it is deleted and 2 once it is; `day` is the last one in which something was written, so many times and so many bytes. The body of a
      // piece comes last, as a column after it is read through all of it.
      this.sql.exec(`CREATE TABLE box (kind TEXT, invite TEXT, most INTEGER, gone INTEGER, size INTEGER, day INTEGER, writes INTEGER, taken INTEGER);
        CREATE TABLE piece (hash TEXT PRIMARY KEY, at INTEGER, size INTEGER, body BLOB);
        CREATE TABLE held (number INTEGER PRIMARY KEY, at INTEGER, size INTEGER, pieces TEXT)`);
      this.sql.exec('INSERT INTO box VALUES (?, ?, ?, ?, 0, 0, 0, 0)', kind, invite, most, gone);
    });
  }

  /** Where this is cut off, asking again ends it: the box is gone from its first step on. */
  async end(key) {
    const box = this.about();
    if (!box) return this.none(box);
    if (box.gone === 2) return say(200, {});
    this.ctx.storage.transactionSync(() => this.sql.exec('UPDATE box SET gone = 1; DELETE FROM piece; DELETE FROM held'));
    await this.env.INVITE.get(this.env.INVITE.idFromName(box.invite)).back(key);
    // For the room that they took. That the box was there stays, so that a device that had it hears so.
    await this.ctx.storage.deleteAll();
    if (!this.about()) this.table({...box, gone: 2});
    return say(200, {});
  }

  /** Counts a write of `size` bytes: why it may not be today, or undefined. */
  write(box, size) {
    const now = Date.now(), day = Math.floor(now / DAY_MS), {writes, taken} = box.day === day ? box : {writes: 0, taken: 0};
    if (writes >= WRITES_MOST[box.kind] || taken + size > DAY_TIMES * box.most) return refuse(429, 'the box took in as much as it may in a day', {wait: Math.ceil(((day + 1) * DAY_MS - now) / 1000)});
    this.sql.exec('UPDATE box SET day = ?, writes = ?, taken = ?', day, writes + 1, taken + size);
  }

  async take(name, bytes) {
    if (!bytes.byteLength) return refuse(400, 'the piece is empty');
    if (await sha256(bytes) !== name) return refuse(400, 'the body is not the one that was signed');
    const box = this.about(), none = this.none(box);
    if (none) return none;
    const there = this.rows('SELECT 1 FROM piece WHERE hash = ?', name).length > 0, size = there ? 0 : bytes.byteLength;
    // What is held now and before, and what comes to be held.
    if (box.size + size > 3 * box.most) return refuse(413, 'the box is full', {most: box.most});
    const late = this.write(box, size);
    if (late) return late;
    // One that is there may be about to go, as nothing holds it.
    if (there) this.sql.exec('UPDATE piece SET at = ? WHERE hash = ?', Date.now(), name);
    else {
      this.sql.exec('INSERT INTO piece VALUES (?, ?, ?, ?)', name, Date.now(), size, bytes);
      this.sql.exec('UPDATE box SET size = size + ?', size);
    }
    if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now() + DAY_MS);
    return say(201, {});
  }

  hold(number, pieces) {
    const box = this.about(), none = this.none(box);
    if (none) return none;
    if (!Array.isArray(pieces) || !pieces.length || pieces.length > PIECES_MOST || new Set(pieces).size < pieces.length || !pieces.every(name => typeof name === 'string' && /^[0-9a-f]{64}$/.test(name))) return refuse(400, `say its pieces, ${PIECES_MOST} at most, each once`);
    const [newest] = this.held();
    // The answer to the same request may have been lost.
    if (newest?.number === number && newest.pieces.join() === pieces.join()) return say(200, {});
    // Another device wrote first. What it wrote stays, and this one must read it.
    if (number !== (newest?.number ?? 0) + 1) return refuse(409, 'the box holds another number', {number: newest?.number ?? 0});
    const late = this.write(box, 0);
    if (late) return late;
    let size = 0;
    for (const name of pieces) {
      const [piece] = this.rows('SELECT size FROM piece WHERE hash = ?', name);
      if (!piece) return refuse(400, 'a piece is not here', {piece: name});
      size += piece.size;
    }
    if (size > box.most) return refuse(413, 'that is more than the box may hold', {most: box.most});
    this.ctx.storage.transactionSync(() => {
      this.sql.exec('INSERT INTO held VALUES (?, ?, ?, ?)', number, Date.now(), size, JSON.stringify(pieces));
      this.sql.exec('DELETE FROM held WHERE number < ?', number - 1);
      this.clean(Infinity);
    });
    return say(201, {});
  }

  /** Drops the pieces that no content has and that came before `then`: whether others are left that none has. */
  clean(then) {
    const kept = new Set(this.held().flatMap(({pieces}) => pieces)), rest = this.rows('SELECT hash, at, size FROM piece').filter(({hash}) => !kept.has(hash));
    for (const {hash, at, size} of rest) {
      if (at >= then) continue;
      this.sql.exec('DELETE FROM piece WHERE hash = ?', hash);
      this.sql.exec('UPDATE box SET size = size - ?', size);
    }
    return rest.some(({at}) => at >= then);
  }
  /** Drops what was sent and never held. */
  async alarm() {
    const box = this.about();
    if (box && !box.gone && this.ctx.storage.transactionSync(() => this.clean(Date.now() - DAY_MS / 2))) await this.ctx.storage.setAlarm(Date.now() + DAY_MS);
  }
}

/** The boxes that one invite made: a key is one box, of one kind. */
export class Invite extends DurableObject {
  /** Counts a box of `kind`, of which there may be `most`: why there may be no more, or undefined. */
  take(key, kind, most) {
    const {sql} = this.ctx.storage, one = (text, ...values) => sql.exec(text, ...values).toArray()[0];
    sql.exec('CREATE TABLE IF NOT EXISTS made (key TEXT PRIMARY KEY, kind TEXT, gone INTEGER)');
    const made = one('SELECT kind, gone FROM made WHERE key = ?', key);
    if (made) return made.kind === kind && !made.gone ? undefined : 'that key has or had another box';
    if (one('SELECT count(*) AS count FROM made WHERE kind = ? AND NOT gone', kind).count >= most) return `the invite has made all the ${kind}s that it may`;
    if (one('SELECT count(*) AS count FROM made').count >= MADE_MOST) return 'the invite is used up';
    sql.exec('INSERT INTO made VALUES (?, ?, 0)', key, kind);
  }
  back(key) { this.ctx.storage.sql.exec('UPDATE made SET gone = 1 WHERE key = ?', key); }
}
