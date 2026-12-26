// What the desktop notes of its own work, for whoever wants to know what is slow or goes wrong: the tab's own program keeps it
// (cmd/cosmic/tabos/measure.tl), and `desk measure` asks for it. It goes nowhere else.
//
//   event(kind, name, ms, more)   something that happened, once
//   time(kind, name, ms, failed)  how long some work took: many are counted, and only that is kept
//
// Names and values are words of this code and numbers. What a person typed, what a file or a host is called and what an error
// says stay out, as any of it may be a secret. The one exception is what a person's own programs and apps are called: the tab's
// own program keeps the name of a .tl file, and turns any other first word into a command that it knows, or into "other".
const EVERY_MS = 10_000, HOLDS_MS = 300_000, EVENTS_MOST = 500, MINUTE_MOST = 30, LEFT = 'measured', SHIFT_LEAST = 0.02, INPUT_LEAST = 200, FELT_LEAST = 50, PROGRAM_MOST = 1000, BYTES_MOST = 400_000;
/** What each program named so far: past NAMES_MOST, its next is `other`. */
const NAMES_MOST = 500, names = new Map();
/** A few words and numbers of `more`. */
const few = more => Object.fromEntries(Object.entries(more ?? {}).filter(([key, value]) => /^\w{1,40}$/.test(key) && (Number.isFinite(value) || typeof value === 'boolean' || typeof value === 'string' && value.length <= 80)).slice(0, 8));
/** What a jump may have happened in, the narrowest first. */
const SPOTS = ['.told', '.talk', '.term', '.app', '.tools', '.body', '.window'];
let events = [], times = new Map(), keep = null, started = false, handed = null, minute = 0, many = new Map();

/** `value`, with no more of a number than a tenth, but for a share, which is less than one. */
const short = value => typeof value === 'number' && value > 1 ? Math.round(value * 10) / 10 : value;

/** Notes that work of the kind `kind` took `ms`. */
export function time(kind, name, ms, failed = false) {
  const under = 2 ** Math.max(-2, Math.ceil(Math.log2(ms || 0.25))), key = `${kind} ${name} ${under}`;
  let one = times.get(key);
  if (!one) times.set(key, one = {kind, name, count: 0, failed: 0, total: 0, most: 0});
  one.count++; one.failed += failed ? 1 : 0; one.total += ms; one.most = Math.max(one.most, ms);
}
/** Adds `calls` of one kind of work that a program counted by itself. */
function add(kind, name, {under, count, failed, total, most}) {
  if (![count, failed].every(Number.isSafeInteger) || ![under, total, most].every(Number.isFinite) || !(under > 0) || !(failed >= 0 && failed <= count && count <= 1e7) || !(total >= 0 && total <= 1e10) || !(most >= 0 && most <= 1e10)) return;
  const key = `${kind} ${name} ${under}`, one = times.get(key);
  if (!one) return void times.set(key, {kind, name, count, failed, total, most});
  one.count += count; one.failed += failed; one.total += total; one.most = Math.max(one.most, most);
}
/** Takes what the person's program `called` measured of itself, in lines as cosmic/measure.tl writes them. Its spans and events have the names that it gave
 *  them. Its SQL and what else the library told of may hold more than the program's own words, so they have the program's name alone. */
export function from(called, text) {
  called = called.replace(/^(\/home\/tab|\.)\//, '');
  if (!names.has(called)) names.set(called, new Set());
  const known = names.get(called), named = ({kind, name}) => {
    if (/^(sql|serve|child)$/.test(kind)) return called;
    if (!/^(span|event)$/.test(kind) || typeof name !== 'string') return null;
    const it = `${called} ${name.slice(0, 80)}`;
    return known.has(it) || known.size < NAMES_MOST && known.add(it) ? it : 'other';
  };
  let [times, events] = [PROGRAM_MOST, PROGRAM_MOST];
  // A line that the limit cuts is no JSON any more.
  for (const line of text.slice(0, BYTES_MOST).split('\n')) if (line) try {
    const {time: one, event: it} = JSON.parse(line), name = named(one ?? it);
    if (name && one && times-- > 0) add(one.kind, name, one);
    if (name && it && events-- > 0) note(Number.isSafeInteger(it.at) ? it.at : Date.now(), it.kind, name, Number.isFinite(it.ms) ? it.ms : undefined, few(it.more));
  } catch { /* It is none of them. */ }
}
/** Notes that `kind` happened, and how long it took where that is known. More of one kind than MINUTE_MOST a minute are only counted. */
export function event(kind, name, ms, more = {}) {
  if (ms !== undefined) time(kind, name, ms, more.ok === false);
  note(Date.now(), kind, name, ms, more);
}
function note(at, kind, name, ms, more) {
  const now = Math.floor(Date.now() / 60_000);
  if (now !== minute) { minute = now; many.clear(); }
  many.set(kind, (many.get(kind) ?? 0) + 1);
  if (many.get(kind) > MINUTE_MOST || events.length >= EVENTS_MOST) return;
  events.push({at, kind, name, ms: short(ms), more: Object.fromEntries(Object.entries(more).map(([name, value]) => [name, short(value)]))});
}
/** Notes that work of the kind `kind` took `ms`, and, where that is long enough to be felt, when. */
export function felt(kind, name, ms) { if (ms < FELT_LEAST) time(kind, name, ms); else event(kind, name, ms); }
/** Does `work`, notes how long it took as `time` does, and gives what it gives. */
export async function timed(kind, name, work) {
  const began = performance.now();
  let failed = true;
  try { const got = await work(); failed = false; return got; } finally { time(kind, name, performance.now() - began, failed); }
}

/** The place in this page's code that `error` came from, such as `kernel.js:120:7`. What stands before is the error's text. */
function place(error) {
  const stack = String(error?.stack ?? ''), said = String(error);
  return /\/([\w-]+\.m?js:\d+:\d+)\)?$/m.exec(stack.startsWith(said) ? stack.slice(said.length) : stack)?.[1];
}
const wrong = (error, at) => event('error', place(error) ?? at ?? 'unknown', undefined, {what: error?.name});
const leaf = url => /^https?:/.test(url) && url.startsWith(location.origin) ? /[\w.-]*$/.exec(url)[0] : '';

/** Has the browser tell of `type`, where it knows that. */
function watch(type, heard, how) {
  if (!PerformanceObserver.supportedEntryTypes?.includes(type)) return;
  new PerformanceObserver(list => { for (const entry of list.getEntries()) heard(entry); }).observe({type, buffered: true, ...how});
}
addEventListener('error', ({error, filename, lineno, colno}) => { if (error || filename) wrong(error, `${leaf(filename ?? '')}:${lineno}:${colno}`); });
addEventListener('unhandledrejection', ({reason}) => wrong(reason));
// A frame that took more than 50 ms, and the script that had most of it.
watch('long-animation-frame', ({duration, blockingDuration, scripts}) => {
  const [first] = [...scripts].sort((a, b) => b.duration - a.duration);
  event('frame', first ? `${leaf(first.sourceURL) || 'other'}${first.sourceFunctionName ? ':' + first.sourceFunctionName : ''}` : 'layout', duration, {blocked: blockingDuration, script: first?.duration, layout: first?.forcedStyleAndLayoutDuration, scripts: scripts.length});
});
// From a key or a press to the picture that answers it, where that took 16 ms or more.
watch('event', ({name, duration, processingStart, processingEnd, startTime, interactionId}) => {
  if (!interactionId) return;
  if (duration < INPUT_LEAST) time('input', name, duration); else event('input', name, duration, {waited: processingStart - startTime, worked: processingEnd - processingStart});
}, {durationThreshold: 16});
// What jumped, by the share of the page that did.
watch('layout-shift', ({value, hadRecentInput, sources}) => {
  const at = sources?.[0]?.node, node = at?.closest ? at : at?.parentElement;
  if (value >= SHIFT_LEAST) event('shift', SPOTS.find(name => node?.closest(name))?.slice(1) ?? 'page', undefined, {share: value, asked: hadRecentInput});
});

/** What a start of the page took so far, by when it reached `step`. */
const steps = {};
export function reached(step) { steps[step] ??= Math.round(performance.now()); }

/** Hands on what was noted so far, or keeps it for the next start where there is nobody to take it. */
export async function flush() {
  if (!keep || (!events.length && !times.size)) return;
  const batch = {events, times: [...times.values()]};
  events = []; times = new Map(); handed = batch;
  await keep(batch).catch(() => {});
  if (handed === batch) handed = null;
}
/** What this browser is, and which version of the page. */
function here() {
  const agent = navigator.userAgent, [, browser, version] = /(Edg)\w*\/(\d+)/.exec(agent) ?? /(Firefox|Chrome|Version)\/(\d+)/.exec(agent) ?? [];
  return {page: /\/([0-9a-f]{10})\/measure\.js$/.exec(import.meta.url)?.[1], browser: browser === 'Version' ? 'Safari' : browser, version: Number(version), cores: navigator.hardwareConcurrency, width: innerWidth, height: innerHeight};
}
/** Notes the start of this page, to which all that comes after it belongs: `ms` until its prompt, and none where it had none. */
function start(ms, more) {
  const loaded = performance.getEntriesByType('resource'), [page] = performance.getEntriesByType('navigation'), name = page?.type ?? 'navigate';
  events.unshift({at: Math.round(performance.timeOrigin), kind: 'start', name, ms, more: {...steps, answer: page?.responseEnd, files: loaded.length, bytes: loaded.reduce((sum, one) => sum + (one.transferSize ?? 0), 0), ...here(), ...more}});
  if (ms !== undefined) time('start', name, ms);
  started = true;
}
/** What a page left for the next start, or null. */
function left() { try { return JSON.parse(localStorage[LEFT] ?? 'null'); } catch { return null; } }
/** What is noted here is given by `take` from now on. `more` is what is known of this start, and `counts()` what there is now. */
export function begin(take, more, counts) {
  reached('prompt');
  // What the page before had not handed on belongs to its own start, which this one's `start` ends.
  const before = left();
  delete localStorage[LEFT];
  start(steps.prompt, more);
  keep = take;
  Promise.resolve(before && take({...before, left: true})).catch(() => {}).then(flush);
  setInterval(flush, EVERY_MS);
  const holds = () => navigator.storage.estimate().then(({usage}) => event('holds', 'page', undefined, {memory: performance.memory?.usedJSHeapSize, stored: usage, ...counts()}), () => {});
  holds();
  setInterval(() => { if (!document.hidden) holds(); }, HOLDS_MS);
  addEventListener('visibilitychange', () => { if (document.hidden) flush(); });
  // A worker may not hear any more of a page that goes.
  addEventListener('pagehide', put_by);
}
/** Leaves what is noted here for the next start. That is no sealed place, so what a person's programs are called stays out. */
function put_by() {
  if (!events.length && !times.size) return;
  if (!started) start(undefined, {});
  const bare = one => ({...one, ...(/^(program|app|view|draw|span|event|sql|serve|child)$/.test(one.kind) ? {name: 'other'} : {}), ...(one.more ? {more: {...one.more, app: undefined}} : {})}), before = left();
  const batch = {events: [...before?.events ?? [], ...events.map(bare)].slice(-EVENTS_MOST), times: [...before?.times ?? [], ...[...times.values()].map(bare)].slice(-EVENTS_MOST)};
  events = []; times = new Map();
  try { localStorage[LEFT] = JSON.stringify(batch); } catch { /* No room. */ }
}
/** The tab's own program ended, and takes nothing any more: the next start does, also what it had in hand. */
export function broken() {
  if (handed) { events.unshift(...handed.events); for (const one of handed.times) times.set(one, one); }
  // However many events there were.
  events.push({at: Date.now(), kind: 'error', name: 'node', more: {}});
  keep = handed = null; put_by();
}
/** What was measured is to be gone, and nothing more is noted. */
export function forget() { keep = null; events = []; times = new Map(); removeEventListener('pagehide', put_by); }
