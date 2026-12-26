// Keeps desktops that their owners sealed: boxes of numbered contents, each with a public key for its name.
//
// It can open none of what it holds. Who has a box's private key may read, write and delete it, and no one else learns that it is
// there. `desk` boxes hold a desktop; `door` boxes hold, sealed by a passkey, the key of one. To make a box takes an invite. The desk that
// the first invite made is the owner's: its key makes the other invites, sees how much each holds, and ends them.
//
//   POST   /1/KEY              {"invite", "kind"}: makes the box
//   GET    /1/KEY              the number, time and pieces of what it holds now, and of what it held before
//   PUT    /1/KEY/piece/HASH   takes a piece, named by its SHA-256
//   GET    /1/KEY/piece/HASH
//   PUT    /1/KEY/NUMBER       {"pieces": [HASH]}: these are now what it holds, where NUMBER is the next one
//   DELETE /1/KEY              forgets all of it, and KEY makes no other box
//
// For the owner's KEY alone:
//
//   PUT    /1/KEY/invite/NAME  {"hash"}: an invite by that name, whose code has that SHA-256; it takes the place of one that holds nothing
//   GET    /1/KEY/invite/NAME  what came of it
//   DELETE /1/KEY/invite/NAME  ends it, with the boxes that it made
//   GET    /1/KEY/invites      the first of them by name, and with /NAME those after it
//   PUT    /1/KEY/feedback     {"key"}: what seals feedback to the owner, whose secret half this never sees
//   GET    /1/KEY/feedback/NUMBER   one, as it was sealed
//   DELETE /1/KEY/feedback/NUMBER
//
// And for every desk:
//
//   GET    /1/KEY/feedback     to the owner, what waits; to others, the key to seal it with
//   POST   /1/KEY/feedback     what that key sealed
//
// And for a KEY of anyone, who asks for an invite:
//
//   POST   /1/KEY/ask          the hash of a code that the asker made, 64 letters of hex, and what the owner's key sealed: one waits with the feedback
//   GET    /1/KEY/ask          that key, and whether the owner said `yes`, by PUT /1/OWNER/feedback/NUMBER {"name"}: the code is an invite then
//
// Every request says `Authorization: Cosmic TIME HASH SIGNATURE`: milliseconds since 1970, the SHA-256 of the body, and the Ed25519
// signature by KEY of the text that `signed` makes. All but the time is in hex.
import {DurableObject} from 'cloudflare:workers';

const PIECE_MOST = 1 << 20, ASK_MOST = 64 << 10, DOOR_MOST = 4096, SKEW_MS = 300_000, DAY_MS = 86_400_000;
/** The most pieces in one content. */
const PIECES_MOST = 512;
/** What a box may write in a day: so many times, and so many times its size. All boxes share what the account may write and read in one. */
const WRITES_MOST = {desk: 6000, door: 100}, DAY_TIMES = 16;
/** What an invite may have: so many desks and doors at a time, and the most bytes that a desk of it holds. */
const OWNER = {desk: 1, door: 40, bytes: 200e6}, GUEST = {desk: 1, door: 8, bytes: 50e6};
/** The most boxes that an invite makes in all, those that are gone among them; how long it may make a desk; and how many are told at once. */
const MADE_MOST = 100, UNUSED_MS = 7 * DAY_MS, PAGE = 100;
/** How much feedback an invite may send in a day, and how much waits for the owner at most. */
const SAID_DAY = 10, SAID_MOST = 200;
/** How often one network asks for an invite in a day, how many wait at most, how long one waits, and how large it is. */
const ASKED_DAY = 3, ASKED_MOST = 50, ASKED_MS = 30 * DAY_MS, ASKED_SIZE = 16 << 10;
const NOBODY = 'the store has no owner now who could read it: try again another day';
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

/** The one list of invites. */
const list = env => env.INVITES.get(env.INVITES.idFromName(''));
const box_of = (env, key) => env.BOX.get(env.BOX.idFromName(key));
/** Invites as the owner is told of them. */
const told = (env, rows) => Promise.all(rows.map(async ({name, until, desk, made}) => ({name, until, made, desk: desk && await box_of(env, desk).brief()})));

/** Lets through what the box's own key signed: nothing else reaches a box. The body is read here, as a box that waits for one costs. */
async function ask(request, env) {
  const {method, headers} = request;
  if (!(await env.LIMIT.limit({key: headers.get('cf-connecting-ip') ?? ''})).success) return refuse(429, 'too many requests', {wait: 60});
  const {pathname, search, host} = new URL(request.url);
  const [, key, what, number, name, all, after, feedback, which, asks] = /^\/1\/([0-9a-f]{64})(?:\/(?:piece\/([0-9a-f]{64})|([1-9][0-9]{0,14})|invite\/([a-z0-9][a-z0-9-]{0,39})|(invites)(?:\/([a-z0-9][a-z0-9-]{0,39}))?|(feedback)(?:\/([1-9][0-9]{0,14}))?|(ask)))?$/.exec(pathname) ?? [];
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

  const box = box_of(env, key);
  if (name || all) {
    if (!await box.owns()) return refuse(403, 'only the owner of the store invites');
    if (all && method === 'GET') {
      const rows = await list(env).page(after ?? '');
      return say(200, {now: Date.now(), invites: await told(env, rows), more: rows.length === PAGE});
    }
    if (name && method === 'GET') {
      const [one] = await told(env, await list(env).one(name));
      return one ? say(200, {now: Date.now(), ...one}) : refuse(404, 'no such invite');
    }
    if (name && method === 'DELETE') {
      // Where this is cut off, the invite makes no more, and asking again ends it.
      const one = await list(env).ending(name);
      if (!one) return refuse(404, 'no such invite');
      await Promise.all(one.keys.map(key => box_of(env, key).end(key, true)));
      // By its hash, as another may have the name by now.
      await list(env).ended(one.hash);
      return say(200, {});
    }
    if (!(name && method === 'PUT')) return refuse(405, 'no such request');
  }
  let desk;
  if (feedback) {
    desk = await box.desk();
    if (desk?.gone) return box.tell();
    if (!desk) return refuse(403, 'only a stored desktop has feedback');
    if ((which || method === 'PUT') && !desk.owner) return refuse(403, 'only the owner of the store reads feedback');
    if (which && method !== 'PUT') {
      const body = method === 'GET' ? await list(env).said(Number(which)) : method === 'DELETE' ? await list(env).done(Number(which)) : undefined;
      if (body === undefined) return refuse(405, 'no such request');
      return !body ? refuse(404, 'no such feedback') : method === 'GET' ? new Response(body, {headers: {'content-type': 'application/octet-stream'}}) : say(200, {});
    }
    if (method === 'GET') return say(200, {now: Date.now(), owner: desk.owner, ...await list(env).waiting(desk.owner)});
    if (method !== 'PUT' && method !== 'POST') return refuse(405, 'no such request');
  }
  if (asks && method === 'GET') return say(200, await list(env).answer(key));
  if (method === 'GET') return what ? box.give(what) : number ? refuse(405, 'no such request') : box.tell();
  if (method === 'DELETE' && !what && !number && !feedback && !asks) return box.end(key);
  if (!(feedback || method === 'PUT' ? feedback || what || number || name : method === 'POST' && !what && !number)) return refuse(405, 'no such request');
  const length = headers.get('content-length'), most = what || (feedback && method === 'POST') ? PIECE_MOST : ASK_MOST;
  if (!length) return refuse(411, 'say how long the body is');
  if (Number(length) > most) return refuse(413, 'the request is too large');
  const bytes = await request.arrayBuffer();
  if (bytes.byteLength > most) return refuse(413, 'the request is too large');
  if (what) return what === hash ? box.take(what, bytes) : refuse(400, 'the piece has another name than its hash');
  if (await sha256(bytes) !== hash) return refuse(400, 'the body is not the one that was signed');
  if (asks) {
    const code = new TextDecoder().decode(bytes.slice(0, 64)), from = headers.get('cf-connecting-ip') ?? '';
    if (bytes.byteLength <= 64 || bytes.byteLength > ASKED_SIZE || !/^[0-9a-f]{64}$/.test(code)) return refuse(400, 'say the hash of a code, and some words');
    // Of IPv6, one network has what a provider gives one customer at most.
    const why = await list(env).ask(key, code, from.includes(':') ? [...from.split('::')[0].split(':'), ...(from.includes('::') ? ['0', '0'] : [])].slice(0, 3).join(':') : from, bytes.slice(64));
    return why ? refuse(403, why) : say(201, {});
  }
  if (feedback && method === 'POST') {
    const why = bytes.byteLength ? await list(env).say(desk.invite, bytes) : 'the feedback is empty';
    // Not 429, at which a desktop saves no more for a while.
    return why ? refuse(403, why) : say(201, {});
  }
  let said;
  try { said = JSON.parse(new TextDecoder().decode(bytes)); } catch { return refuse(400, 'the body is no JSON'); }
  if (number) return box.hold(Number(number), said?.pieces);
  if (which) {
    if (typeof said?.name !== 'string' || !/^[a-z0-9][a-z0-9-]{0,39}$/.test(said.name)) return refuse(400, 'say a name');
    const why = await list(env).yes(Number(which), said.name);
    return why ? refuse(409, why) : say(201, {});
  }
  if (feedback) {
    if (typeof said?.key !== 'string' || !/^[0-9a-f]{2368}$/.test(said.key)) return refuse(400, 'say the key');
    await list(env).hear(key, said.key);
    return say(201, {});
  }
  if (name) {
    if (typeof said?.hash !== 'string' || !/^[0-9a-f]{64}$/.test(said.hash)) return refuse(400, 'say the hash of its code');
    const added = await list(env).add(name, said.hash);
    return added ? say(201, added) : refuse(409, 'that invite is in use');
  }
  const {invite, kind} = said ?? {};
  if (typeof invite !== 'string' || (kind !== 'desk' && kind !== 'door')) return refuse(400, 'say the invite, and desk or door');
  return box.make(key, kind, await sha256(encoder.encode(invite)));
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

  /** The invite of a desk, whether it is the owner's and whether it is deleted; null for no desk. */
  desk() { const box = this.about(); return box?.kind === 'desk' ? {invite: box.invite, owner: this.owns(), gone: box.gone > 0} : null; }
  /** Whether this is the owner's desk: `OWNER` is the SHA-256 of the first invite's code, a secret of the Worker. */
  owns() { const box = this.about(); return Boolean(box && !box.gone && box.kind === 'desk' && box.invite === this.env.OWNER); }
  /** How large its newest content is and when it came, for the owner: null for no content. */
  brief() { const box = this.about(), [newest] = box && !box.gone ? this.held() : []; return newest ? {size: newest.size, at: newest.at} : null; }

  give(name) {
    const none = this.none(this.about());
    if (none) return none;
    const [piece] = this.rows('SELECT body FROM piece WHERE hash = ?', name);
    return piece ? new Response(piece.body, {headers: {'content-type': 'application/octet-stream'}}) : refuse(404, 'no such piece');
  }

  /** Where this is cut off, the invite has counted a box that is not there: asking again with the same key makes it. */
  async make(key, kind, invite) {
    if (this.about()) return refuse(409, 'that key has or had a box');
    const {why, bytes} = await list(this.env).take(invite, key, kind);
    if (why) return refuse(403, why);
    if (this.about()) return refuse(409, 'that key has or had a box');
    this.table({kind, invite, most: kind === 'door' ? DOOR_MOST : bytes, gone: 0});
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

  /** Where this is cut off, asking again ends it: the box is gone from its first step on. With `ever`, one that is about to be made is not. */
  async end(key, ever) {
    const box = this.about();
    if (!box && ever) this.table({kind: 'desk', invite: '', most: 0, gone: 2});
    if (!box) return this.none(box);
    if (box.gone === 2) return say(200, {});
    this.ctx.storage.transactionSync(() => this.sql.exec('UPDATE box SET gone = 1; DELETE FROM piece; DELETE FROM held'));
    await list(this.env).back(key);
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

/** All invites, and the boxes that each made: a key is one box, of one kind. */
export class Invites extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    // `until` is when it stops to make a desk, and `ending` is 1 while it is deleted.
    this.sql.exec(`CREATE TABLE IF NOT EXISTS invite (name TEXT PRIMARY KEY, hash TEXT UNIQUE, until INTEGER, ending INTEGER) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS made (key TEXT PRIMARY KEY, invite TEXT, kind TEXT, gone INTEGER) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS made_by ON made (invite, kind, gone);
      CREATE TABLE IF NOT EXISTS owner (key TEXT);
      CREATE TABLE IF NOT EXISTS sent (invite TEXT, at INTEGER);
      CREATE TABLE IF NOT EXISTS feedback (number INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, at INTEGER, size INTEGER, body BLOB);
      CREATE TABLE IF NOT EXISTS ask (number INTEGER PRIMARY KEY, key TEXT UNIQUE, hash TEXT, network TEXT, at INTEGER)`);
  }
  rows(text, ...values) { return this.sql.exec(text, ...values).toArray(); }

  /** Counts a box of `kind` for the invite whose code has that `hash`: the most bytes of a desk, or why there may be no more. */
  take(hash, key, kind) {
    const owner = hash === this.env.OWNER, [invite] = this.rows('SELECT until, ending FROM invite WHERE hash = ?', hash), may = owner ? OWNER : GUEST;
    if (!owner && (!invite || invite.ending)) return {why: 'no such invite'};
    const [there] = this.rows('SELECT invite, kind, gone FROM made WHERE key = ?', key);
    if (there) return there.invite === hash && there.kind === kind && !there.gone ? {bytes: may.bytes} : {why: 'that key has or had another box'};
    const made = this.rows('SELECT kind, gone FROM made WHERE invite = ?', hash);
    if (!owner && kind === 'desk' && Date.now() > invite.until) return {why: 'the invite is over: ask for another'};
    if (!owner && kind === 'door' && !made.some(one => one.kind === 'desk' && !one.gone)) return {why: 'a door needs a desk'};
    if (made.filter(one => one.kind === kind && !one.gone).length >= may[kind]) return {why: `the invite has made all the ${kind}s that it may`};
    if (made.length >= MADE_MOST) return {why: 'the invite is used up'};
    this.sql.exec('INSERT INTO made VALUES (?, ?, ?, 0)', key, hash, kind);
    return {bytes: may.bytes};
  }
  back(key) {
    const [made] = this.rows('UPDATE made SET gone = 1 WHERE key = ? AND NOT gone RETURNING invite, kind', key);
    // What was sealed to the owner's desk opens nowhere now, and nothing more is to be sealed to it.
    if (made?.kind === 'desk' && made.invite === this.env.OWNER) this.sql.exec('DELETE FROM owner; DELETE FROM ask WHERE number IN (SELECT number FROM feedback); DELETE FROM feedback');
  }

  /** Makes the invite `name`: whether it `replaced` one, whose code serves no more, or null where that has boxes. */
  add(name, hash, ms = UNUSED_MS) {
    const [there] = this.rows('SELECT hash, ending FROM invite WHERE name = ?', name);
    // The answer to the same request may have been lost.
    if (there?.hash === hash && !there.ending) return {replaced: false};
    if (hash === this.env.OWNER || this.rows('SELECT 1 FROM invite WHERE hash = ?', hash).length || (there && (there.ending || this.live(there.hash).length))) return null;
    if (there) this.ended(there.hash);
    this.sql.exec('INSERT INTO invite VALUES (?, ?, ?, 0)', name, hash, Date.now() + ms);
    return {replaced: Boolean(there)};
  }
  live(hash) { return this.rows('SELECT key FROM made WHERE invite = ? AND NOT gone', hash).map(({key}) => key); }
  /** Has the invite make nothing more: its hash and the keys of its boxes, or null where there is no such invite. */
  ending(name) {
    const [there] = this.rows('UPDATE invite SET ending = 1 WHERE name = ? RETURNING hash', name);
    return there ? {hash: there.hash, keys: this.live(there.hash)} : null;
  }
  ended(hash) {
    this.sql.exec('DELETE FROM made WHERE invite = ?', hash);
    this.sql.exec('DELETE FROM invite WHERE hash = ?', hash);
  }
  /** `made` is whether it ever made a desk, and `desk` the key of the one that it has, or null. */
  told(where, value) {
    return this.rows(`SELECT name, until, (SELECT key FROM made WHERE invite = hash AND kind = 'desk' AND NOT gone) AS desk,
      EXISTS (SELECT 1 FROM made WHERE invite = hash AND kind = 'desk') AS made FROM invite WHERE ${where} ORDER BY name LIMIT ${PAGE}`, value).map(row => ({...row, made: row.made === 1}));
  }
  /** Has feedback be sealed with `key` from now on. What waits is for the one before, and stays. */
  hear(by, key) { if (this.rows('SELECT 1 FROM made WHERE key = ? AND NOT gone', by).length) this.ctx.storage.transactionSync(() => { this.sql.exec('DELETE FROM owner'); this.sql.exec('INSERT INTO owner VALUES (?)', key); }); }
  /** The key, and for the `owner` what waits, oldest first. */
  waiting(owner) {
    this.forget(Date.now());
    const [is] = this.rows('SELECT key FROM owner');
    return {key: is?.key ?? null, ...(owner ? {feedback: this.rows('SELECT number, name, at, size, number IN (SELECT number FROM ask) AS asks FROM feedback ORDER BY number').map(one => ({...one, asks: one.asks === 1}))} : {})};
  }
  /** Keeps feedback of the desk that `hash` made: why not, or undefined. What was sent is counted by itself, as the owner deletes it. */
  say(hash, body) {
    const now = Date.now();
    this.sql.exec('DELETE FROM sent WHERE at < ?', now - DAY_MS);
    if (!this.waiting(false).key) return NOBODY;
    if (this.rows('SELECT 1 FROM sent WHERE invite = ?', hash).length >= SAID_DAY) return `that is all for today: ${SAID_DAY} in a day`;
    if (this.rows('SELECT count(*) AS count FROM feedback WHERE number NOT IN (SELECT number FROM ask)')[0].count >= SAID_MOST) return 'too much waits for the owner already: try again in some days';
    const [from] = this.rows('SELECT name FROM invite WHERE hash = ?', hash);
    this.sql.exec('INSERT INTO sent VALUES (?, ?)', hash, now);
    this.sql.exec('INSERT INTO feedback (name, at, size, body) VALUES (?, ?, ?, ?)', from?.name ?? '', now, body.byteLength, body);
  }
  /** Keeps that `key` asks for an invite, whose code has that `hash`: why not, or undefined. The network is kept for a day. */
  async ask(key, hash, network, body) {
    const now = Date.now();
    this.forget(now);
    if (this.rows('SELECT 1 FROM ask WHERE key = ?', key).length) return;
    if (!this.waiting(false).key) return NOBODY;
    if (this.rows("SELECT 1 FROM ask WHERE network = ? AND network <> ''", network).length >= ASKED_DAY) return 'your network asked often enough today: try again tomorrow';
    if (this.rows('SELECT count(*) AS count FROM feedback WHERE number IN (SELECT number FROM ask)')[0].count >= ASKED_MOST) return 'too many wait for an answer already: try again in some days';
    this.ctx.storage.transactionSync(() => {
      const [{number}] = this.rows("INSERT INTO feedback (name, at, size, body) VALUES ('', ?, ?, ?) RETURNING number", now, body.byteLength, body);
      this.sql.exec('INSERT INTO ask VALUES (?, ?, ?, ?, ?)', number, key, hash, network, now);
    });
    if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(now + DAY_MS);
  }
  /** Forgets who asked too long ago, and the networks of a day ago. */
  forget(now) {
    this.sql.exec('DELETE FROM feedback WHERE number IN (SELECT number FROM ask WHERE at < ?)', now - ASKED_MS);
    this.sql.exec('DELETE FROM ask WHERE at < ?', now - ASKED_MS);
    this.sql.exec("UPDATE ask SET network = '' WHERE at <= ?", now - DAY_MS);
  }
  /** Forgets also where nobody asks any more. */
  async alarm() {
    this.forget(Date.now());
    const [{first, some}] = this.rows("SELECT min(CASE WHEN network <> '' THEN at END) AS first, count(*) AS some FROM ask");
    if (some) await this.ctx.storage.setAlarm((first ?? Date.now()) + DAY_MS);
  }
  /** What `key`, which asked, may know: the owner's key, whether it `waits`, and whether there was a `yes` whose invite still serves. */
  answer(key) {
    const is = this.waiting(false), [one] = this.rows('SELECT number IN (SELECT number FROM feedback) AS waits, hash IN (SELECT hash FROM invite WHERE NOT ending AND until > ?) AS yes FROM ask WHERE key = ?', Date.now(), key);
    return {...is, waits: one?.waits === 1, yes: one?.yes === 1};
  }
  /** Has the one who asked in `number` be invited by that `name`, for as long as one waits: why not, or undefined. */
  yes(number, name) {
    const [one] = this.rows('SELECT hash FROM ask WHERE number = ?', number), [there] = one ? this.rows('SELECT name, NOT ending AND until > ? AS serves FROM invite WHERE hash = ?', Date.now(), one.hash) : [];
    if (there && !there.serves) return 'that invite is over: they can ask again';
    if (there) return there.name === name ? undefined : `they are invited already, as ${there.name}`;
    if (!one || !this.said(number)) return 'nobody asks for an invite there';
    // Another one's invite is not replaced by this.
    if (this.rows('SELECT 1 FROM invite WHERE name = ?', name).length || !this.add(name, one.hash, ASKED_MS)) return 'an invite by that name is there already: say another name';
    this.sql.exec("UPDATE ask SET network = '', at = ? WHERE number = ?", Date.now(), number);
    this.done(number);
  }
  /** One, or null; and whether one was there to delete. */
  said(number) { return this.rows('SELECT body FROM feedback WHERE number = ?', number)[0]?.body ?? null; }
  done(number) { return this.rows('DELETE FROM feedback WHERE number = ? RETURNING number', number).length > 0; }

  one(name) { return this.told('name = ?', name); }
  page(after) { return this.told('name > ?', after); }
}
