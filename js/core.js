// What the modules beside this file share: cosmic as wasm, started once, whose functions answer at once.
import {Host} from './host.mjs';

const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}), lenient = new TextDecoder();
const INTEGRITY = '@INTEGRITY@', MOST = 1 << 28, PIECE = 1 << 25;

/** Why cosmic refused: `kind` as a Failure of cosmic has it, or `raised` for a mistake of the caller. */
export class CosmicError extends Error {
  constructor(message, kind, call) { super(message); Object.assign(this, {name: 'CosmicError', kind, call}); }
}

// What a call sends grows here, for each call anew: a getter or an iterator of the caller may itself call cosmic.
let out, view, end;
const fresh = () => { out = new Uint8Array(1 << 10); view = new DataView(out.buffer); end = 0; };
const room = more => {
  if (end + more <= out.length) return;
  if (end + more > MOST) throw new RangeError('more than 256 MiB in one call');
  const old = out;
  out = new Uint8Array(Math.max(end + more, 2 * old.length)); out.set(old.subarray(0, end)); view = new DataView(out.buffer);
};
const put = {
  byte(v) { room(1); out[end++] = v; },
  count(v) { room(4); view.setUint32(end, v, true); end += 4; },
  integer(v) { room(8); const all = BigInt(v); if (BigInt.asIntN(64, all) !== all) throw new RangeError(`${v} is past 64 bits`); view.setBigInt64(end, all, true); end += 8; },
  number(v) { room(8); view.setFloat64(end, v, true); end += 8; },
  text(v) {
    if (v.isWellFormed?.() === false) throw new TypeError('the text holds half of a surrogate pair, which UTF-8 cannot say');
    // Room for the worst text of its length, unless that is more than a call may carry.
    if (end + 4 + 3 * v.length > MOST) return put.bytes(encoder.encode(v));
    room(4 + 3 * v.length); const {written} = encoder.encodeInto(v, out.subarray(end + 4)); view.setUint32(end, written, true); end += 4 + written;
  },
  bytes(v) { room(4 + v.length); view.setUint32(end, v.length, true); out.set(v, end + 4); end += 4 + v.length; },
};
// What a call gave, and how far it has been read.
let from, seen, at = 0;
const get = {
  byte: () => from[at++], count: () => { at += 4; return seen.getUint32(at - 4, true); }, number: () => { at += 8; return seen.getFloat64(at - 8, true); },
  wide: () => { at += 8; return seen.getBigInt64(at - 8, true); },
  integer() {
    const v = get.wide(), n = Number(v);
    if (!Number.isSafeInteger(n)) throw new RangeError(`the integer ${v} is past what a number of JavaScript holds`);
    return n;
  },
  bytes() { const n = get.count(); at += n; return from.slice(at - n, at); },
  text() {
    const n = get.count(); at += n;
    try { return decoder.decode(from.subarray(at - n, at)); } catch { throw new RangeError('cosmic gave bytes that are no UTF-8 text'); }
  },
};

const said = v => v === undefined ? 'nothing' : v === null ? 'null' : Array.isArray(v) ? 'an array' : typeof v === 'object' ? v.constructor?.name ?? 'an object' : typeof v === 'function' ? 'a function'
  : typeof v === 'string' ? JSON.stringify(v.length > 40 ? v.slice(0, 40) + '…' : v) : `${typeof v} ${String(v)}`;
const wrong = (v, want) => { throw new TypeError(`want ${want}, got ${said(v)}`); };
/** The bytes of a value, or null where it has none. */
const raw = v => v instanceof Uint8Array ? v : v instanceof ArrayBuffer ? new Uint8Array(v) : ArrayBuffer.isView(v) ? new Uint8Array(v.buffer, v.byteOffset, v.byteLength) : null;
/** Whether `v` is an object that was written out, in this page or in a frame of it, and no Map, Date or other class, whose content its keys do not show. */
const plain = v => {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return false;
  const proto = Object.getPrototypeOf(v); return proto === null || Object.getPrototypeOf(proto) === null;
};
const LONG = 200;
/** Does `work`, and puts `name` before why it failed: the place in what the caller gave, but for the outer part of a very deep one. */
const within = (name, work, most = LONG) => {
  try { return work(); } catch (error) {
    if ((error instanceof TypeError || error instanceof RangeError) && error.message.length < most) error.message = `${name.length > LONG ? name.slice(0, LONG) + '…' : name}: ${error.message}`;
    throw error;
  }
};
const data = v => { if (typeof v === 'string') put.text(v); else put.bytes(raw(v) ?? wrong(v, 'text or bytes')); };
const isData = v => typeof v === 'string' || raw(v) !== null;
const isWhole = v => typeof v === 'bigint' || Number.isSafeInteger(v);

// The forms of a value that says what it is, by the byte before it. wire.tl has the same numbers.
const FORMS = [() => null, get.integer, get.number, get.text, () => get.byte() !== 0, get.bytes, () => counted(() => FORMS[get.byte()]()), () => object(get.text, () => FORMS[get.byte()]())];
const counted = one => { const n = get.count(), list = []; for (let i = 0; i < n; i++) list.push(one()); return list; };
/** An object made of pairs, so that a key such as `__proto__` is a key as any other. */
const object = (key, one) => Object.fromEntries(counted(() => { const k = key(); return [k, one()]; }));
/** Writes a value that says what it is. `more` writes what is no number, text, boolean or null. */
const tagged = (v, more) => {
  if (v === null) put.byte(0);
  else if (isWhole(v)) { put.byte(1); put.integer(v); }
  else if (typeof v === 'number') { put.byte(2); put.number(v); }
  else if (typeof v === 'string') { put.byte(3); put.text(v); }
  else if (typeof v === 'boolean') { put.byte(4); put.byte(+v); }
  else more(v);
};
const json = {
  put: v => tagged(v, v => {
    if (Array.isArray(v)) { put.byte(6); const n = v.length; put.count(n); for (let i = 0; i < n; i++) within(`[${i}]`, () => json.put(v[i])); }
    else if (plain(v)) { const all = Object.entries(v).filter(([, one]) => one !== undefined); put.byte(7); put.count(all.length); for (const [k, one] of all) { put.text(k); within(k, () => json.put(one)); } }
    else wrong(v, 'what JSON can say');
  }),
  get: () => FORMS[get.byte()](), is: () => true,
};

/** The types of the calls: how each is written to cosmic and read back, and whether a value `is` one, for a union. */
export const T = {
  self: {put: v => v instanceof Held ? v.put() : wrong(v, 'an object of cosmic')},
  string: {put: data, get: get.text, is: isData},
  bytes: {put: data, get: get.bytes, is: isData},
  /** An integer that is often past 2^53, such as a moment in nanoseconds: always a bigint, so that its type is one. */
  wide: {put: v => isWhole(v) ? put.integer(v) : wrong(v, 'an integer'), get: get.wide, is: isWhole},
  integer: {put: v => isWhole(v) ? put.integer(v) : wrong(v, 'an integer'), get: get.integer, is: isWhole},
  number: {put: v => typeof v === 'number' ? put.number(v) : wrong(v, 'a number'), get: get.number, is: v => typeof v === 'number'},
  boolean: {put: v => typeof v === 'boolean' ? put.byte(+v) : wrong(v, 'a boolean'), get: () => get.byte() !== 0, is: v => typeof v === 'boolean'},
  json,
  param: {put: v => tagged(v, v => { const bytes = raw(v) ?? wrong(v, 'a number, text, a boolean, bytes or null'); put.byte(5); put.bytes(bytes); })},
  row: {get: () => counted(() => FORMS[get.byte()]())},
  /** `had` tells what is absent, as undefined, from the null of JSON. */
  optional: of => {
    const absent = v => v === undefined || v === null && of !== json, had = () => get.byte() ? of.get() : undefined;
    return {put(v) { if (absent(v)) put.byte(0); else { put.byte(1); of.put(v); } }, had, get: () => had() ?? null, is: v => absent(v) || of.is(v)};
  },
  enum: values => ({put: v => values.includes(v) ? put.text(v) : wrong(v, `one of ${values.map(one => JSON.stringify(one)).join(', ')}`), get: get.text, is: v => values.includes(v)}),
  list: of => ({
    put(v) {
      if (typeof v === 'string' || typeof v?.[Symbol.iterator] !== 'function') wrong(v, 'an array');
      const list = Array.isArray(v) ? v : [...v], n = list.length; put.count(n);
      // A getter in it may make the array longer or shorter: what is counted is what is sent.
      for (let i = 0; i < n; i++) within(`[${i}]`, () => of.put(list[i]));
    },
    get: () => counted(of.get), is: v => Array.isArray(v),
  }),
  map: (key, of) => ({
    put(v) { const pairs = v instanceof Map ? [...v] : plain(v) ? Object.entries(v) : wrong(v, 'an object or a Map'); put.count(pairs.length); for (const [k, one] of pairs) within(String(k), () => { key.put(k); of.put(one); }); },
    get: () => key === T.integer || key === T.bytes ? new Map(counted(() => { const k = key.get(); return [k, of.get()]; })) : object(key.get, of.get),
    is: v => v instanceof Map || plain(v),
  }),
  record: (name, fields) => ({
    put(v) {
      if (!plain(v)) wrong(v, name);
      for (const one of Object.keys(v)) if (!Object.hasOwn(fields, one)) throw new TypeError(`${name} has no \`${one}\`: it has ${Object.keys(fields).join(', ')}`);
      for (const one in fields) within(one, () => fields[one].put(v[one]));
    },
    get: () => { const v = {}; for (const one in fields) { const type = fields[one], got = (type.had ?? type.get)(); if (got !== undefined) v[one] = got; } return v; },
    is: plain,
  }),
  union: members => ({
    put(v) { const i = members.findIndex(one => one.is(v)); if (i < 0) throw new TypeError(`got ${said(v)}, which is none of the forms this takes`); put.byte(i); members[i].put(v); },
    get: () => members[get.byte()].get(), is: v => members.some(one => one.is(v)),
  }),
  held: (of, name) => ({put: v => v instanceof of ? v.put() : wrong(v, name), get: () => new of(get.integer()), is: v => v instanceof of}),
  /** A type that is looked up at its first use, as it may be of a module that is still loading. */
  later: find => ({put: v => find().put(v), get: () => find().get(), is: v => find().is(v)}),
};

/** An object that stays in cosmic, such as an open database. */
export class Held {
  #id;
  constructor(id) { this.#id = id; gone.register(this, [new.target.release, id], this); }
  put() { put.integer(this.#id); }
  /** Lets cosmic drop it. A `using` does so at the end of its block, and the collector some time after the last use. */
  [Symbol.dispose ?? Symbol.for('Symbol.dispose')]() {
    if (this.#id === 0) return;
    try { if (this.constructor.closes) this.close(); } finally { gone.unregister(this); release(this.constructor.release, this.#id); this.#id = 0; }
  }
}
const release = (number, id) => { if (!broken) ask(number, () => put.integer(id)); };
const gone = new FinalizationRegistry(([number, id]) => release(number, id));

// The program, as core/wasm/host.mjs runs it, but by hand: it answers a call within one resume.
let line, reply = [], got = 0, broken = null;
const lines = [];
const host = new Host({args: ['cosmic'], out: (_fd, bytes) => { lines.push(lenient.decode(bytes)); if (lines.length > 100) lines.shift(); }, schemes: {js: (_url, stream) => {
  line = stream; stream.open = true;
  return {write: bytes => { reply.push(bytes.slice()); got += bytes.length; }, close() {}, unsent: () => 0};
}}});
const url = new URL('./cosmic.wasm', import.meta.url);
// A page has the bytes checked by the browser. Node cannot fetch a file.
const module = url.protocol === 'file:' ? await WebAssembly.compile(await (await import('node:fs/promises')).readFile(url))
  : await WebAssembly.compileStreaming(fetch(url, {integrity: INTEGRITY}));
const {exports} = await WebAssembly.instantiate(module, {wasi_snapshot_preview1: host.calls()});
host.memory = exports.memory;
if (exports.cosmic_wasm_start() !== -1) throw new Error('cosmic did not start: ' + lines.join(''));

function ask(number, write) {
  if (broken) throw broken;
  const around = [out, view, end];
  let sent;
  try { fresh(); end = 4; put.count(number); write(); view.setUint32(0, end - 4, true); sent = out.subarray(0, end); } finally { [out, view, end] = around; }
  reply = []; got = 0;
  try {
    // The program takes all that is there before it waits again, and a stream holds 64 MiB at most.
    let first = 0;
    for (; sent.length - first > PIECE; first += PIECE) { line.push(sent.subarray(first, first + PIECE)); if (exports.cosmic_wasm_resume() !== -1) throw new Error('cosmic ended: ' + lines.join('')); }
    line.push(sent.subarray(first));
    for (let left = 1000; !got || got < 4 + new DataView(reply[0].buffer).getUint32(0, true); left--) {
      if (left === 0) throw new Error('this call waits for something, which a call from JavaScript cannot');
      if (exports.cosmic_wasm_resume() !== -1) throw new Error('cosmic ended: ' + lines.join(''));
    }
  } catch (error) { broken = error; throw error; }
  if (reply.length === 1) from = reply[0]; else { from = new Uint8Array(got); let to = 0; for (const part of reply) { from.set(part, to); to += part.length; } }
  reply = []; seen = new DataView(from.buffer); at = 5;
}
/** Calls the function that cosmic knows by `number`, and gives what it returns: nothing, a value, or an array of several. */
export function call(number, name, takes, gives, given) {
  ask(number, () => { for (let i = 0; i < takes.length; i++) if (takes[i] === T.self) takes[i].put(given[i]); else within(`${name}, argument ${i + 1 - (takes[0] === T.self)}`, () => takes[i].put(given[i]), Infinity); });
  if (from[4] === 0) return within(name, () => gives.length < 2 ? gives[0]?.get() : gives.map(one => one.get()), Infinity);
  const words = lenient.decode(from.subarray(5)), cut = words.indexOf('\0');
  throw from[4] === 1 ? new CosmicError(words.slice(cut + 1), words.slice(0, cut), name) : new CosmicError(words.split('\n')[0].replace(/^\S+:\d+: /, ''), 'raised', name);
}

/** The files that `Sqlite.open` and `Hash.file` see: in memory, and of this page alone. */
export const files = {
  write(path, bytes) {
    const all = typeof bytes === 'string' ? encoder.encode(bytes) : raw(bytes) ?? wrong(bytes, 'text or bytes');
    host.parents(path); if (!host.nodes.has(path)) host.make(path, 'file');
    const node = host.nodes.get(path); node.bytes.resize(0); node.bytes.write(all, 0);
  },
  read(path) { const node = host.nodes.get(path); if (!node?.bytes) return null; const into = new Uint8Array(node.bytes.size); node.bytes.read(into, 0); return into; },
};
