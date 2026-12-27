// What the modules beside this file share: cosmic as wasm, started once. A function answers at once, or, where it may wait, by a promise.
import {Host} from './host.mjs';
import {fetched} from './worker_http.mjs';

const encoder = new TextEncoder(), decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}), lenient = new TextDecoder();
const INTEGRITY = '@INTEGRITY@', GIVEN = 0xFFFFFFFF, WAITS = 2 ** 31, MOST = 1 << 28, PIECE = 1 << 25, DEEPEST = 100;

/** Why cosmic refused: `kind` as a Failure of cosmic has it, or `raised` for a mistake of the caller. */
export class CosmicError extends Error {
  constructor(message, kind, call, how) { super(message, how); Object.assign(this, {name: 'CosmicError', kind, call}); }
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
  /** One whose place takes a bigint too. */
  any() { const v = get.wide(), n = Number(v); return Number.isSafeInteger(n) ? n : v; },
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
const FORMS = [() => null, get.any, get.number, get.text, () => get.byte() !== 0, get.bytes, () => counted(() => FORMS[get.byte()]()), () => object(get.text, () => FORMS[get.byte()]())];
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
  self: {put: v => v instanceof Held ? put.integer(Held.number(v)) : wrong(v, 'an object of cosmic')},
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
  enum: values => ({put: v => values.includes(v) ? put.text(v) : wrong(v, `one of ${values.map(one => JSON.stringify(one)).join(', ')}`), get: get.text, is: v => values.includes(v), only: values.length === 1 ? values[0] : undefined}),
  /** The last of a function that takes any number of values: a list, whose values are told by their place. */
  rest: of => ({put(v) { put.count(v.length); v.forEach((one, i) => within(`value ${i + 1} of the last`, () => of.put(one))); }}),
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
    // Of several, the one whose `kind` it says.
    is: v => plain(v) && (fields.kind?.only === undefined || v.kind === fields.kind.only),
  }),
  union: members => ({
    put(v) { const i = members.findIndex(one => one.is(v)); if (i < 0) throw new TypeError(`got ${said(v)}, which is none of the forms this takes`); put.byte(i); members[i].put(v); },
    get: () => members[get.byte()].get(), is: v => members.some(one => one.is(v)),
  }),
  /** `of` is its class, and `is` the names of all that it is: a function may take an interface. */
  held: (of, name) => { const is = v => v instanceof Held && v.constructor.is?.includes(name) === true; return {put: v => is(v) ? put.integer(Held.number(v)) : wrong(v, name), get: () => new of(get.integer()), is}; },
  /** A function: one of JavaScript, that cosmic calls, or one that cosmic gave, called by the number `invoke`. One that `walks` gives a value of
   *  each step until it has none, so a page gets an iterator. */
  function: (takes, gives, invoke, walks, waits) => {
    const Given = class extends Held { static release = invoke + 1; };
    // At the end only the first value is there, and says so.
    const each = {get: () => { const first = gives[0].get(); return first === null || gives.length < 2 ? first : [first, ...gives.slice(1).map(type => type.get())]; }};
    return {
      put: v => { if (typeof v !== 'function') wrong(v, 'a function'); const id = ++last; lent.set(id, {work: v, takes, gives, to: lending}); lending.mine.push(id); put.integer(id); },
      get() {
        const held = new Given(get.integer()), step = (...given) => (waits ? wait : call)(invoke, 'a function of cosmic', [T.self, ...takes], walks ? [each] : gives, [held, ...given]);
        if (!walks) return step;
        return {next() { const value = step(); return value === null ? {done: true, value: undefined} : {done: false, value}; }, [Symbol.iterator]() { return this; }};
      },
      is: v => typeof v === 'function',
    };
  },
  /** A type that is looked up at its first use, as it may be of a module that is still loading. */
  later: find => ({put: v => find().put(v), get: () => find().get(), is: v => find().is(v), get only() { return find().only; }}),
};

/** An object that stays in cosmic, such as an open database. */
export class Held {
  #id;
  constructor(id) { this.#id = id; gone.register(this, [new.target.release, id], this); }
  /** Its number. No method, as a type of cosmic may have one of any name. */
  static number(held) { return held.#id; }
  /** Lets cosmic drop it. A `using` does so at the end of its block, and the collector some time after the last use. */
  [Symbol.dispose ?? Symbol.for('Symbol.dispose')]() {
    if (this.#id === 0) return;
    const {ends} = this.constructor, was = depth;
    // However deep it stands, as nothing else can end it.
    try { depth = 0; if (ends) this[ends](); } finally { depth = was; this.#gone(); }
  }
  #gone() { gone.unregister(this); release(this.constructor.release, this.#id); this.#id = 0; }
  /** Does so for one whose end may wait, at the end of an `await using`. */
  static async end(held) {
    if (held.#id === 0) return;
    const {ends} = held.constructor;
    try { if (ends) await held[ends](); } finally { if (held.#id !== 0) held.#gone(); }
  }
}
/** An object of cosmic whose functions give promises. */
export class Waiting extends Held {
  [Symbol.asyncDispose ?? Symbol.for('Symbol.asyncDispose')]() { return Held.end(this); }
}
// So `using` refuses one, whose end it would not wait for.
Object.defineProperty(Waiting.prototype, Symbol.dispose ?? Symbol.for('Symbol.dispose'), {value: undefined});
const release = (number, id) => { if (!broken) ask(number, () => put.integer(id), 'the end of an object'); };
const gone = new FinalizationRegistry(([number, id]) => release(number, id));

// The program, as core/wasm/host.mjs runs it, but by hand: a call resumes it, and has its answer then unless the call waits.
let parts = [], broken = null, parks = 0;
const lines = [], streams = {};
const host = new Host({args: ['cosmic'], out: (_fd, bytes) => { lines.push(lenient.decode(bytes)); if (lines.length > 100) lines.shift(); }, schemes: {tls: fetched, js: (url, stream) => {
  streams[url.slice(3)] = stream; stream.open = true;
  return {write: bytes => parts.push(bytes.slice()), close() {}, unsent: () => 0};
}}});
const url = new URL('./cosmic.wasm', import.meta.url);
// A page has the bytes checked by the browser. Node cannot fetch a file.
const module = url.protocol === 'file:' ? await WebAssembly.compile(await (await import('node:fs/promises')).readFile(url))
  : await WebAssembly.compileStreaming(fetch(url, {integrity: INTEGRITY}));
const {exports} = await WebAssembly.instantiate(module, {wasi_snapshot_preview1: host.calls()});
host.memory = exports.memory;
if (exports.cosmic_wasm_start() !== -1) throw new Error('cosmic did not start: ' + lines.join(''));

/** What the program waits for: how many streams, and how long at most in nanoseconds, below 0 for no limit. */
const waiting = () => { const record = exports.cosmic_wasm_waiting.value; return {count: host.view.getUint32(record + 4, true), most: host.view.getBigInt64(record + 8, true)}; };
/** Whether it waits for the page and nothing else. */
const idle = () => { const {count, most} = waiting(); return count === 2 && most < 0n; };

// The calls that have no answer yet, by number, and what cosmic said that nothing has read yet.
const calls = new Map(), inbox = [];
let named = 0;
/** Has the program go on until all of it waits, or it lets the page have the thread in between. */
function resume() {
  if (broken) throw broken;
  parks++;
  try { if (exports.cosmic_wasm_resume() !== -1) throw new Error('cosmic ended: ' + lines.join('')); } catch (error) {
    broken = error;
    for (const one of calls.values()) one.fail?.(error);
    calls.clear();
    throw error;
  }
  // It writes a message whole before it waits.
  for (let i = 0; i < parts.length;) {
    let all = parts[i++]; const want = 4 + new DataView(all.buffer).getUint32(0, true);
    if (all.length < want) { const whole = new Uint8Array(want); let to = 0; for (let part = all; ; part = parts[i++]) { whole.set(part, to); to += part.length; if (to === want) break; } all = whole; }
    inbox.push(all);
  }
  parts = [];
}
/** The bytes that `write` puts, after their length and `number`. */
function message(number, write) {
  const around = [out, view, end];
  try { fresh(); end = 4; put.count(number); write(); view.setUint32(0, end - 4, true); return out.subarray(0, end); } finally { [out, view, end] = around; }
}
/** Gives the program the message `sent`, and has it go on. */
function post(sent) {
  // A stream holds 64 MiB at most.
  for (let first = 0; first < sent.length; first += PIECE) { streams.calls.push(sent.subarray(first, first + PIECE)); do resume(); while (streams.calls.unread > 0); }
}
/** Sends the call `one` of the function `number`, and gives the number of the call. */
function send(number, write, one) {
  if (broken) throw broken;
  const id = named = named % 0xFFFFFFFF + 1, sent = message(number, () => { put.count(id); write(); });
  calls.set(id, one); one.running = true; post(sent); return id;
}
const open = (all, first) => { from = all; seen = new DataView(all.buffer); at = first; };
/** Does what a message of cosmic's asks: it has the answer to a call, or calls a function of the page. */
function handle(all) {
  if (all[4] === 3) return lend(all);
  if (all[4] === 4) { lent.delete(Number(new DataView(all.buffer).getBigInt64(9, true))); return; }
  const id = new DataView(all.buffer).getUint32(5, true), one = calls.get(id); calls.delete(id); if (one) { one.running = false; one.over(all); }
}

// The functions of the page that cosmic may call, by the number it has of each, until it says that nothing there holds one.
const lent = new Map();
let last = 0, lending = {mine: []}, depth = 0, newest = 0;
/** Calls the function of the page that cosmic asks for, and sends what it gives, or that it threw: later, for one that gives a promise. */
function lend(all) {
  open(all, 5); const id = get.count(), of = get.count(), one = lent.get(get.integer()); newest = id;
  // A call may have tasks of its own, as http has for `dial`: then it is the one that the function was given to, while that runs.
  const by = calls.get(of) ?? (one?.to.running ? one.to : undefined);
  const give = work => {
    let sent;
    try {
      const v = work();
      if (typeof v?.then === 'function') {
        if (by?.now) v.then(null, () => {});
        if (by?.now) throw new TypeError(`a function that ${by.name} calls cannot be async: ${by.name} does not wait for it`);
        v.then(v => later(() => v), error => later(() => { throw error; }));
        return;
      }
      sent = message(GIVEN, () => { put.count(id); put.byte(0); if (one.gives.length === 1) within('what the function gave', () => one.gives[0].put(v)); else one.gives.forEach((type, i) => within(`what the function gave, ${i + 1}`, () => type.put(v[i]))); });
      // What one threw before cosmic asked for this one, it has dealt with.
      if (by?.thrown?.newest < id) by.thrown = undefined;
    } catch (error) {
      if (broken) throw broken;
      let words = 'a function of the page threw';
      try { words = lenient.decode(encoder.encode(String(error?.message ?? error).slice(0, 500))) || words; } catch { /* It has no words. */ }
      // A task of the library called it, as to log: no call would throw this, and it would end the program.
      if (of === 0 && one?.gives.length === 0) { queueMicrotask(() => { throw error; }); post(message(GIVEN, () => { put.count(id); put.byte(0); })); return; }
      if (by) by.thrown = {error, words, newest};
      sent = message(GIVEN, () => { put.count(id); put.byte(1); put.text(words); });
    }
    post(sent);
  };
  // Where cosmic has ended, each call that waits has been told.
  const later = work => { try { give(work); drive(); } catch (error) { if (error !== broken) throw error; } };
  give(() => {
    if (!one) throw new TypeError('cosmic let this function go');
    return one.work(...one.takes.map(type => type.get()));
  });
}

let driving = false;
/** Has the program go on as what it waits for comes, and does what it asks, until it waits for the next call alone. */
async function drive() {
  if (driving) return host.changed();
  driving = true;
  try {
    // Whoever called goes on first.
    await null;
    for (;;) {
      while (inbox.length > 0) handle(inbox.shift());
      if (broken || idle()) return;
      const was = parks;
      await host.wait(exports.cosmic_wasm_waiting.value, () => parks !== was);
      if (parks === was) resume();
    }
  } catch (error) { if (error !== broken) throw error; } finally { driving = false; }
}

/** Calls the function `number`, and has its answer: each function of the page that it asks for is called first. */
function ask(number, write, name, one = {now: true, name}) {
  let all;
  one.over = got => { all = got; };
  const id = send(number, write, one);
  while (!all) {
    if (inbox.length > 0) handle(inbox.shift());
    else if (waiting().most === 0n) resume();
    else {
      calls.delete(id); one.running = false; streams.stuck.push(new Uint8Array(1)); do resume(); while (streams.stuck.unread > 0); drive();
      throw new CosmicError(`${name} waits for something, and gives no promise`, 'raised', name);
    }
  }
  if (inbox.length > 0 || !idle()) drive();
  return all;
}
/** What the answer `all` to the call `one` holds: nothing, a value, or an array of several. */
function given(all, one, gives) {
  const {name} = one;
  open(all, 9);
  if (all[4] === 0) return within(name, () => gives.length < 2 ? gives[0]?.get() : gives.map(one => one.get()), Infinity);
  const words = lenient.decode(all.subarray(9)), cut = words.indexOf('\0');
  // What the page threw goes on to whoever made the call: as it was, or as the cause of what cosmic made of it.
  const thrown = one.thrown && words.includes(one.thrown.words) ? {cause: one.thrown.error} : undefined;
  if (all[4] === 2 && thrown) throw thrown.cause;
  throw all[4] === 1 ? new CosmicError(words.slice(cut + 1), words.slice(0, cut), name, thrown) : new CosmicError(words.split('\n')[0].replace(/^\S+:\d+: /, ''), 'raised', name);
}
/** What puts the arguments of a call, and notes the functions that it lends: one that the page calls from within another has its own. */
const puts = (takes, values, one) => () => {
  const around = lending, {name} = one; lending = one;
  try { for (let i = 0; i < takes.length; i++) if (takes[i] === T.self) takes[i].put(values[i]); else within(`${name}, argument ${i + 1 - (takes[0] === T.self)}`, () => takes[i].put(values[i]), Infinity); }
  // Cosmic never hears of them.
  catch (error) { for (const id of one.mine) lent.delete(id); throw error; } finally { lending = around; }
};
/** Calls the function that cosmic knows by `number`, and gives what it returns. */
export function call(number, name, takes, gives, values) {
  const one = {now: true, name, mine: []};
  if (depth === DEEPEST) throw new CosmicError(`calls within calls are more than ${DEEPEST} deep`, 'raised', name);
  let all;
  try { depth++; all = ask(number, puts(takes, values, one), name, one); } finally { depth--; }
  return given(all, one, gives);
}
/** Calls one that may wait, and resolves to what it returns. */
export async function wait(number, name, takes, gives, values) {
  const one = {name, mine: [], values};
  let all;
  try {
    all = await new Promise((over, fail) => { Object.assign(one, {over, fail}); send(number + WAITS, puts(takes, values, one), one); drive(); });
  } finally {
    // The functions that it was given know it, and may be there for long.
    one.values = one.over = one.fail = undefined;
  }
  return given(all, one, gives);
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
