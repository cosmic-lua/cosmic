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
//   DELETE /1/KEY              forgets all of it
//
// Every request says `Authorization: Cosmic TIME HASH SIGNATURE`: milliseconds since 1970, the SHA-256 of the body, and the Ed25519
// signature by KEY of the text that `signed` makes. All but the time is in hex.
import {DurableObject} from 'cloudflare:workers';
import invites from './invites.json';

const PIECE_MOST = 4 << 20, ASK_MOST = 64 << 10, SKEW_MS = 300_000, DAY_MS = 86_400_000;
/** The most pieces in one content, and how many times its size a box may take in, new and old, in a day. */
const PIECES_MOST = 512, DAY_TIMES = 16;
const ORIGINS = /^(https:\/\/(use\.cosmic\.as|cosmic-desktop\.cosmic-as\.workers\.dev)|http:\/\/localhost:\d+)$/;

const encoder = new TextEncoder();
const hex = bytes => Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, '0')).join('');
const unhex = text => Uint8Array.from(text.match(/../g), pair => parseInt(pair, 16));
const sha256 = async bytes => hex(await crypto.subtle.digest('SHA-256', bytes));
const say = (status, value, headers) => Response.json(value, {status, headers});
const refuse = (status, why, more, headers) => say(status, {why, ...more}, headers);

/** What a request signs. The host is in it, so that no other server can use it here. */
const signed = (host, method, path, time, hash) => encoder.encode(`cosmic store 1\n${host}\n${method}\n${path}\n${time}\n${hash}\n`);

/** The body of `request`, or null where it has more than `most` bytes. */
async function body(request, most) {
  if (Number(request.headers.get('content-length')) > most) return null;
  const parts = [];
  let size = 0;
  for await (const part of request.body ?? []) {
    if ((size += part.length) > most) return null;
    parts.push(part);
  }
  return new Uint8Array(await new Blob(parts).arrayBuffer());
}

export default {
  async fetch(request, env) {
    const origin = request.headers.get('origin'), cors = ORIGINS.test(origin ?? '') ? {'access-control-allow-origin': origin, vary: 'origin'} : {};
    const answer = request.method === 'OPTIONS'
      ? new Response(null, {status: 204, headers: {'access-control-allow-methods': 'GET, POST, PUT, DELETE', 'access-control-allow-headers': 'authorization, content-type', 'access-control-max-age': '86400'}})
      : await ask(request, env);
    const out = new Response(answer.body, answer);
    for (const [name, value] of Object.entries({...cors, 'cache-control': 'no-store', 'x-content-type-options': 'nosniff'})) out.headers.set(name, value);
    return out;
  },
};

/** Lets through what the box's own key signed: nothing else reaches a box. */
async function ask(request, env) {
  if (!(await env.LIMIT.limit({key: request.headers.get('cf-connecting-ip') ?? ''})).success) return refuse(429, 'too many requests', {}, {'retry-after': '60'});
  const {pathname, search, host} = new URL(request.url);
  const [, key] = /^\/1\/([0-9a-f]{64})(\/piece\/[0-9a-f]{64}|\/[1-9][0-9]{0,14})?$/.exec(pathname) ?? [];
  if (!key || search) return refuse(404, 'no such address');
  const [, time, hash, signature] = /^Cosmic ([0-9]{13}) ([0-9a-f]{64}) ([0-9a-f]{128})$/.exec(request.headers.get('authorization') ?? '') ?? [];
  if (!time) return refuse(401, 'the request is not signed');
  let right = false;
  try {
    right = await crypto.subtle.verify('Ed25519', await crypto.subtle.importKey('raw', unhex(key), 'Ed25519', false, ['verify']), unhex(signature), signed(host, request.method, pathname, time, hash));
  } catch { /* KEY is no key. */ }
  if (!right) return refuse(401, 'the signature is not that of this box');
  // The device's clock may be wrong: it learns what time it is here.
  if (Math.abs(Date.now() - Number(time)) > SKEW_MS) return refuse(401, 'the request is of another time', {now: Date.now()});
  return env.BOX.get(env.BOX.idFromName(key)).fetch(request);
}

/** One box. Its requests come one at a time wherever they touch what is stored. */
export class Box extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
  }
  rows(text, ...values) { return this.sql.exec(text, ...values).toArray(); }
  /** What the box is, or undefined where there is none. Asking makes no table, as anyone may ask for any key of their own. */
  about() {
    return this.rows("SELECT 1 FROM sqlite_master WHERE name = 'box'").length ? this.rows('SELECT * FROM box')[0] : undefined;
  }

  async fetch(request) {
    const [, , key, what, name] = new URL(request.url).pathname.split('/'), {method} = request;
    const [, , hash] = request.headers.get('authorization').split(' ');
    const bytes = await body(request, what === 'piece' ? PIECE_MOST : ASK_MOST);
    if (!bytes) return refuse(413, 'the request is too large');
    if (await sha256(bytes) !== hash) return refuse(400, 'the body is not the one that was signed');
    let said;
    if (what !== 'piece' && bytes.length) try { said = JSON.parse(new TextDecoder().decode(bytes)); } catch { return refuse(400, 'the body is no JSON'); }
    if (!what && method === 'POST') return this.make(key, said);
    const box = this.about();
    if (!box) return refuse(404, 'no such box');
    if (!what && method === 'GET') return say(200, {kind: box.kind, most: box.most, held: this.held()});
    if (!what && method === 'DELETE') return this.end(key, box);
    if (what === 'piece' && method === 'GET') return this.give(name);
    if (what === 'piece' && method === 'PUT') return this.take(box, name, hash, bytes);
    if (what && what !== 'piece' && method === 'PUT') return this.hold(box, Number(what), said?.pieces);
    return refuse(405, 'no such request');
  }

  /** What it holds now, and before that, newest first. */
  held() { return this.rows('SELECT number, at, size, pieces FROM held ORDER BY number DESC').map(row => ({...row, pieces: JSON.parse(row.pieces)})); }

  async make(key, said) {
    const {invite, kind} = said ?? {};
    if (typeof invite !== 'string' || (kind !== 'desk' && kind !== 'door')) return refuse(400, 'say the invite, and desk or door');
    if (this.about()) return refuse(409, 'the box is there already');
    const by = await sha256(encoder.encode(invite)), allows = Object.hasOwn(invites, by) ? invites[by] : null;
    if (!allows) return refuse(403, 'no such invite');
    if (!await this.env.INVITE.get(this.env.INVITE.idFromName(by)).take(key, kind, allows[kind])) return refuse(403, `the invite has made all the ${kind}s that it may`);
    this.ctx.storage.transactionSync(() => {
      this.sql.exec(`CREATE TABLE IF NOT EXISTS box (kind TEXT, invite TEXT, most INTEGER, day INTEGER, taken INTEGER);
        CREATE TABLE IF NOT EXISTS piece (hash TEXT PRIMARY KEY, body BLOB, size INTEGER, at INTEGER);
        CREATE TABLE IF NOT EXISTS held (number INTEGER PRIMARY KEY, at INTEGER, size INTEGER, pieces TEXT)`);
      // Another request may have made it meanwhile.
      if (!this.about()) this.sql.exec('INSERT INTO box VALUES (?, ?, ?, 0, 0)', kind, by, kind === 'door' ? 4096 : allows.bytes);
    });
    return say(201, {});
  }

  /** The invite may make another in its place at once. Where this is cut off between the two, asking again ends it. */
  async end(key, box) {
    await this.env.INVITE.get(this.env.INVITE.idFromName(box.invite)).back(key);
    await this.ctx.storage.deleteAll();
    return say(200, {});
  }

  give(name) {
    const [piece] = this.rows('SELECT body FROM piece WHERE hash = ?', name);
    return piece ? new Response(piece.body, {headers: {'content-type': 'application/octet-stream'}}) : refuse(404, 'no such piece');
  }

  async take(box, name, hash, bytes) {
    if (name !== hash) return refuse(400, 'the piece has another name than its hash');
    if (!bytes.length) return refuse(400, 'the piece is empty');
    const now = Date.now(), day = Math.floor(now / DAY_MS), taken = box.day === day ? box.taken : 0;
    if (this.rows('SELECT 1 FROM piece WHERE hash = ?', name).length) {
      // It may be about to go, as one that nothing holds.
      this.sql.exec('UPDATE piece SET at = ? WHERE hash = ?', now, name);
      return say(200, {});
    }
    // What is held now and before, and what comes to be held.
    const [{size}] = this.rows('SELECT coalesce(sum(size), 0) AS size FROM piece');
    if (size + bytes.length > 3 * box.most) return refuse(413, 'the box is full', {most: box.most});
    if (taken + bytes.length > DAY_TIMES * box.most) return refuse(429, 'the box took in as much as it may in a day', {}, {'retry-after': String(Math.ceil(((day + 1) * DAY_MS - now) / 1000))});
    this.ctx.storage.transactionSync(() => {
      this.sql.exec('INSERT INTO piece VALUES (?, ?, ?, ?)', name, bytes, bytes.length, now);
      this.sql.exec('UPDATE box SET day = ?, taken = ?', day, taken + bytes.length);
    });
    if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(now + DAY_MS);
    return say(201, {});
  }

  hold(box, number, pieces) {
    if (!Array.isArray(pieces) || !pieces.length || pieces.length > PIECES_MOST || !pieces.every(name => typeof name === 'string' && /^[0-9a-f]{64}$/.test(name))) return refuse(400, `say its pieces, ${PIECES_MOST} at most`);
    const [newest] = this.held(), next = (newest?.number ?? 0) + 1;
    // The answer to the same request may have been lost.
    if (newest?.number === number && newest.pieces.join() === pieces.join()) return say(200, {});
    // Another device wrote first. What it wrote stays, and this one must read it.
    if (number !== next) return refuse(409, 'the box holds another number', {number: newest?.number ?? 0});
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

  /** Drops the pieces that no content has and that came before `then`. */
  clean(then) {
    const kept = new Set(this.held().flatMap(({pieces}) => pieces));
    for (const {hash, at} of this.rows('SELECT hash, at FROM piece')) if (!kept.has(hash) && at < then) this.sql.exec('DELETE FROM piece WHERE hash = ?', hash);
  }
  /** Drops what was sent and never held. */
  async alarm() {
    if (!this.about()) return;
    this.clean(Date.now() - DAY_MS / 2);
    if (this.rows('SELECT 1 FROM piece WHERE hash NOT IN (SELECT value FROM held, json_each(held.pieces)) LIMIT 1').length) await this.ctx.storage.setAlarm(Date.now() + DAY_MS);
  }
}

/** The boxes that one invite made. */
export class Invite extends DurableObject {
  take(key, kind, most) {
    const {sql} = this.ctx.storage;
    sql.exec('CREATE TABLE IF NOT EXISTS made (key TEXT PRIMARY KEY, kind TEXT)');
    if (sql.exec('SELECT 1 FROM made WHERE key = ? AND kind = ?', key, kind).toArray().length) return true;
    if (sql.exec('SELECT count(*) AS count FROM made WHERE kind = ?', kind).one().count >= most) return false;
    sql.exec('INSERT OR REPLACE INTO made VALUES (?, ?)', key, kind);
    return true;
  }
  back(key) { this.ctx.storage.sql.exec('DELETE FROM made WHERE key = ?', key); }
}
