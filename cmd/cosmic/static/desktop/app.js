// The desktop: its windows, the store and its lock. The tailnet and the files are cosmic's work, in worker.js; what the
// terminal runs is cosmic's too, each program in a worker of its own (kernel.js).
import {invitation, invitations, stores as invited_to_store, waiting as invited} from './invite.js';
import {Kernel, from64, plain, to64} from './kernel.js';
import {Events} from './events.js';
import {LOOK, PLAIN, base, covered, dress, told, variables} from './look.js';
import {Agent, Asker, Hosts, named, plainly, reached} from './agent.js';
import {Shell} from './shell.js';
import {Chat} from './chat.js';
import {Talk} from './prompt.js';
import {said} from './sight.js';
import {Terminal, bare} from './terminal.js';
import {COSMIC, Unloaded, beside, early, rest} from './parts.js';
import {sky} from './stars.js';
import {dropping, raster} from './drop.js';
import {commenting, noted} from './comment.js';
import {finder, finding} from './find.js';
import {FILE as MARKS, marking} from './marks.js';
import {imaged, pictured} from './picture.js';
import {colored} from './highlight.js';
import {HOLD_MS, runs_app} from './views.js';
import {IOS, PHONE, phone} from './phone.js';
import {follow, taps} from './taps.js';
import {speaks} from './speak.js';
import {timed} from './times.js';
import * as Measure from './measure.js';
Measure.reached('page');

const $ = id => document.getElementById(id);
if (top !== self) { document.body.textContent = 'This page does not run in a frame.'; throw new Error('framed'); }

const TAILSCALE = 'https://controlplane.tailscale.com';
// Its public key, as https://controlplane.tailscale.com/key gave it on 2026-12-24.
const TAILSCALE_KEY = 'mkey:7d2792f9c98d753d2042471536801949104c247f95eac770f8fb321595e2173b';
/** What the page's address names, such as `database`: see cmd/cosmic/tabos/story.tl. */
const NAME = spoken(location.pathname);
/** The name in the path `at`: `database` in /your/database and in the older /your-database, none in the plain address and in /invite, null where nothing is. */
function spoken(at) {
  const found = /^\/(?:index|invite|your(?:[-/](.*?)\/?)?)?$/.exec(at.replace(/\.html$/, ''));
  return found && (found[1] ?? '').toLowerCase();
}
/** Whether the address is /invite, which opens the window that asks for an invite. */
const ASKS = /^\/invite(\.html)?$/.test(location.pathname);
if (location.pathname.startsWith('/your-') && NAME) history.replaceState(history.state, '', `/your/${NAME}${location.search}${location.hash}`);
/** The first store, and any later one: see `stores`. */
const BASE = 'tab-os', STORE = /^tab-os(?:-(\d+))?$/;
/** The version of this page, which names its folder where the page is published, or "". */
const VERSION = /\/([0-9a-f]{10})\/app\.js$/.exec(import.meta.url)?.[1] ?? '';
/** Waits a little for the service worker of a first visit, by which the page in a frame has its rules. */
const governed = () => !navigator.serviceWorker || !VERSION ? null
  : Promise.race([navigator.serviceWorker.ready, new Promise(done => setTimeout(done, 4000))]);
/** Whether the browser itself connects the page in `frame` to nothing, whatever its scripts do. No content policy covers all: a link may
 *  connect ahead, and so does Chromium where a page is about to go. Since 152 it has rules for that, which `held` in sw.js gives. */
const holds = () => /Chrom(?:e|ium)\/(\d+)/.exec(navigator.userAgent)?.[1] >= 152;
const walled = frame => holds() && !!frame.contentDocument?.querySelector('meta[name=held]');
const decoder = new TextDecoder(), encoder = new TextEncoder();

// --- cosmic, by requests and events -----------------------------------------------------------
let worker, count = 0;
const asked = new Map();
function cosmic(what, more = {}) {
  return new Promise((done, fail) => {
    if (!worker) return fail(new Error('the tab is starting'));
    asked.set(++count, [done, fail, what, performance.now()]);
    worker.postMessage({...more, id: count, do: what});
  });
}
/** Ends the tab's own program, and what waits for it. */
function halt() {
  worker?.terminate(); COSMIC.stop(worker); worker = null; joining = up = false;
  waiting?.fail(new Error('the tab started again')); waiting = null;
  for (const [, fail] of asked.values()) fail(new Error('the tab started again'));
  asked.clear(); kernel.cut(); kernel.keeps(null);
}

// The store in use: the directory `pool`, the key of its files, and that key sealed by a passkey, or null.
/** Whether this is the loopback, where a test drives the page. */
const LOCAL = /^(127\.0\.0\.1|localhost)$/.test(location.hostname);
const keep = {pool: null, lock: null, key: undefined};
/** The stores there are, the one to use first: the newest whole one. */
async function stores() {
  const root = await navigator.storage.getDirectory(), all = [];
  // One that is there and cannot be read is no reason to take the store for less than it is.
  const text = (at, name) => at.getFileHandle(name).then(file => file.getFile()).then(file => file.text(), error => { if (error.name === 'NotFoundError') return ''; throw error; });
  // One half written is none: the other is there then.
  const locked = async at => { try { return JSON.parse(await text(at, 'lock')); } catch (error) { if (error instanceof SyntaxError) return null; throw error; } };
  for await (const [name, at] of root.entries()) {
    const [, made] = STORE.exec(name) ?? [];
    if (at.kind === 'directory' && (made || name === BASE)) all.push({name, made: Number(made ?? 0), whole: !made || await text(at, 'whole') === 'yes', lock: await locked(at), key: await text(at, 'key')});
  }
  return all.sort((a, b) => b.whole - a.whole || b.made - a.made);
}
const lines = [];
/** The window of the log is told of many lines at once, and not of its own, `by` 'log'. */
let logged = null;
function note(text, by) { lines.push({at: new Date().toLocaleTimeString(), text: String(text)}); if (lines.length > 500) lines.shift(); if (by !== 'log') logged ??= setTimeout(() => { logged = null; windows.get('log')?.ticks?.(); }, 300); }
/** The bytes of `answer`, which are more than its sender may give where they are over 2 MiB. */
async function limited(answer) {
  const parts = []; let size = 0;
  for (const reader = answer.body?.getReader(); reader;) {
    const {done, value} = await reader.read();
    if (done) break;
    parts.push(value);
    if ((size += value.length) > 2 << 20) { reader.cancel().catch(() => {}); throw new Error('the answer is too large'); }
  }
  return new Uint8Array(await new Blob(parts).arrayBuffer());
}
let looking = null;
const on = {
  ready() { Measure.reached('node'); started(); },
  login({url}) {
    link = url;
    if (waiting) return waiting.login(url);
    const {terminal} = shellWindow();
    terminal.say('\nThis machine must be approved again:\n'); terminal.link(url);
  },
  async up() {
    joining = false; up = true; link = null;
    const s = await cosmic('status');
    waiting?.done(s); waiting = null; looks();
    reopen();
  },
  /** The WireGuard tunnel is up. Where the tab is on a tailnet too, the windows wait for that. */
  async tunnel() { if (await free()) reopen(); },
  down({why}) {
    joining = up = false; link = null; looks();
    cosmic('hello').then(({tunnel}) => { if (tunnel.up) reopen(); }).catch(() => {});
    if (waiting) { waiting.fail(new Error(why || 'given up')); waiting = null; } else if (why) note(why);
  },
  desk({ask, agent, what, with: args}) {
    Promise.resolve().then(() => { const one = agents.get(agent); if (!one) throw new Error('the agent has ended'); return one.act(what, args); })
      .then(value => cosmic('answer', {ask, value}), error => cosmic('answer', {ask, why: error.message})).catch(() => {});
  },
  /** A request of the tab's own program, not of one that runs in it. */
  web({ask, url, bytes, raw, body, ...how}) {
    fetch(url, {...how, body: body ? bytes ? from64(body) : body : undefined, credentials: 'omit', referrerPolicy: 'no-referrer', redirect: 'error', signal: AbortSignal.timeout(raw ? 60_000 : 30_000)}).then(async got => ({status: got.status, body: raw ? to64(await limited(got)) : await got.text()}))
      .then(value => cosmic('answer', {ask, value}), error => cosmic('answer', {ask, why: `${new URL(url).hostname} did not answer: ${error.message}`})).catch(() => {});
  },
  /** Another device saved this desktop while this one changed. */
  store() { ask_elsewhere(); },
  conn(event) { kernel.conn(event); },
  piece({stream, body}) { const take = pieces.get(stream); if (body === undefined) pieces.delete(stream); take?.(body === undefined ? null : from64(body)); },
  // Many files that change at once are looked at once.
  files() {
    looking ??= setTimeout(() => {
      looking = null;
      painted().catch(error => note(error.message));
    }, 150);
  },
  log({text}) { note(text); },
  broken({why}) { note(why); Measure.broken(); halt(); failed?.(new Error(why)); splash('The tab stopped', why, 'Load again', () => location.reload()); },
};

// --- the tailnet ------------------------------------------------------------------------------
let joining = false, up = false, waiting = null, link = null, given = 0;
/** Gives up a join, also one that no node knows of yet, while the control server's key is asked for. */
function giveUp() {
  given++;
  if (waiting && !joining) { waiting.fail(new Error('given up')); waiting = null; }
}
async function join(control, key, name, auth_key, mine = given) {
  if (!key && control === TAILSCALE) key = TAILSCALE_KEY;
  if (!key) {
    const answer = await fetch(control + '/key?v=151', {referrerPolicy: 'no-referrer', credentials: 'omit'}).catch(() => null);
    key = (await answer?.json().catch(() => null))?.publicKey;
    if (!key) throw new Error('the control server did not tell this page its key: give it with --control-key');
  }
  if (mine !== given) throw new Error('given up');
  joining = true;
  try { await cosmic('join', {control, control_key: key, name, auth_key}); } catch (error) { joining = false; throw error; }
}

/** What the shell's commands ask of the tab. */
const tab = {
  hello: () => cosmic('hello'),
  async up({exit, ...how}) {
    if (exit === '') { await cosmic('exit', {name: ''}); looks(); }
    const me = await this.join(how);
    if (!exit) return me;
    await cosmic('exit', {name: exit}); looks();
    return cosmic('status');
  },
  async join({name, control, key, auth, login}) {
    const mine = given, was = await cosmic('hello');
    control = control?.replace(/\/+$/, '');
    if (was.control && control && control !== was.control) throw new Error(`this tab is a machine of ${was.control}: \`cosmic tailscale logout\` first`);
    if (name !== undefined && !/^[a-z0-9]([a-z0-9-]{0,40}[a-z0-9])?$/.test(name)) throw new Error("a machine's name has small letters, digits and -");
    // Another name for the machine is the same machine, which joins again under it.
    if (up && name !== undefined && name !== was.name) await cosmic('down', {again: true});
    if (up) return cosmic('status');
    const server = control ?? (was.control || TAILSCALE);
    if (!/^https?:\/\/[^\s/]+$/.test(server)) throw new Error('--login-server takes an address such as https://headscale.example.com');
    name ??= was.name || 'cosmic';
    if (waiting) throw new Error('another terminal waits for it');
    let own;
    const done = new Promise((done, fail) => { waiting = own = {done, fail, login}; });
    done.catch(() => {});
    if (joining) { if (link) login(link); } else {
      try { await join(server, key ?? (server === was.control ? was.control_key : undefined), name, auth, mine); } catch (error) { if (waiting === own) waiting = null; throw error; }
    }
    return done;
  },
  down() { giveUp(); return cosmic('down'); },
  async logout() {
    giveUp();
    await cosmic('leave'); on.down({why: ''});
    // The next tailnet may be another's.
    await leaveSites();
  },
  /** A command of the terminal that the tab's own program reads: what it says, and may ask first. */
  async command(more) {
    const got = await cosmic('command', {...more, origin: location.origin, page: VERSION, stamp: stamp()});
    if (got.other) await leaveSites();
    return got;
  },
  cancel: () => cosmic('wireguard cancel').catch(() => {}),
  locked: () => !!keep.lock,
  /** Whether to offer a passkey before a secret is kept: there is none, and nobody has said to go on without. */
  unsealed: () => !!self.PublicKeyCredential && !tab.locked() && !open_said,
  async leave_open() { open_said = true; await word('open', true); },
  unask() { Lock.over.abort(new Error('stopped')); Lock.over = new AbortController(); },
  async lock() {
    if (tab.locked()) throw new Error('this tab is locked with a passkey already');
    if (!self.PublicKeyCredential) throw new Error('this browser has no passkeys for this page');
    const {signal} = Lock.over, {lock, secret} = await Lock.make(signal);
    signal.throwIfAborted();
    // The new passkey opens the stored desktop too, where there is one.
    await cosmic('store', {what: 'due'});
    await relock(lock);
    await cosmic('store', {what: 'door', secret: to64(secret)}).catch(error => note(error.message));
    return {id: from64(lock.id), secret};
  },
  /** `cosmic store` with what was `given` for it so far. Another desktop comes with nothing at work beside it. */
  async store(given) {
    const ask = () => tab.command({...given, locked: tab.locked()});
    if (given.words[0] !== 'store' || given.words[1] !== 'open') return ask();
    if (!given.typed) { busy(); return ask(); }
    // What is typed as the other one comes would go with this one.
    return change(async () => {
      await typed_kept(); const at = document.activeElement; $('desk').inert = true;
      try { const got = await ask(); if (got.reload) leaving = true; return got; } finally { if (!leaving) { $('desk').inert = false; at?.focus(); } }
    });
  },
  /** The passkey that the person gives: `own`, that of this tab's lock, which is made where there is none, or `any`. */
  passkey: which => which === 'any' ? Lock.ask() : keep.lock ? Lock.ask(from64(keep.lock.id)) : tab.lock(),
  /** Whether what the person says can reach the owner of the store. */
  reports: async () => (await cosmic('store', {what: 'stands'})).stored === true,
  /** Asks for an invite to the store, in a window. */
  ask_for_invite: () => ask_here(),
  /** Locks this tab with a passkey that was given. */
  sealed_by: async ({id, secret}) => relock(await Lock.seal(id, secret)),
  again: () => { leaving = true; location.reload(); },
  /** What runs in each window, but for the line in the terminal `but`. */
  runs: but => [...windows.values()].flatMap(w => doing(w, but).map(runs => ({window: named(w), runs}))),
  /** Ends what runs, and loads the page anew, which brings the newest version. What is typed and the windows come back. `but` is the terminal that asks. */
  async update(but) {
    for (let left = 3; left && tab.runs(but).length; left--) {
      for (const w of windows.values()) stops(w, but);
      for (const end = Date.now() + 1500; Date.now() < end && tab.runs(but).length;) await new Promise(done => setTimeout(done, 50));
    }
    await change(async () => {
      await typed_kept();
      if (tab.runs(but).length) throw new Error('something began to run just now: `cosmic status` lists it');
      leaving = true;
    });
    location.reload();
  },
  async unlock() {
    if (!tab.locked()) throw new Error('this tab has no lock');
    keep.key = await Lock.open();
    await relock(null);
  },
  /** Saves a cosmic with the desktop in it. */
  download: async () => {
    const {hand, pack} = await import('./carry.js');
    return hand(await pack(cosmic, COSMIC, work => change(async () => { await keepShape(); return kernel.next(work); })));
  },
  erase: () => erase(), secret: (name, value) => cosmic('secret', {name, value}),
  /** What each part of `text`, a file of that name, is: see highlight.js. */
  colors: async (text, name) => (await cosmic('highlight', {text, name})).spans,
  // The programs' own home, of names with a dot, is not shown.
  files: async () => (await cosmic('files')).files.filter(({path}) => !path.startsWith('.')),
  read: async path => new Uint8Array(await (await cosmic('read', {path})).blob.arrayBuffer()),
  hosts: async () => [...await hosts.list()].sort(), forget_hosts, auto: async say => { if (say) await tab.secret('auto', say === 'off' ? say : ''); return desk.auto(); }, write: (path, bytes) => kernel.write(path, bytes),
  /** What `text` names, read in the directory `at` (cmd/cosmic/tabos/meant.tl): {kind, to, line, column}, or null. `home`: where nothing is
   *  there, the home directory and the apps count too. */
  async meant(text, at = '~', home = true) { await ruled(); const got = await cosmic('meant', {text, at, home}); return got.kind ? got : null; },
  async open(what, got) { got ??= await tab.meant(what); if (got && (got.kind !== 'site' || got.ruled)) await goes(got, what); else if (got || !await reopened(what)) browse(what); },
  /** Whether messages may come to the terminals; `on` sets it. */
  messages: async on => !await word('mute', on === undefined ? undefined : !on),
  /** The person chose the model `name`, or none, by `cosmic agent model`. */
  chosen: name => chosen(name),
  hint: async () => (await story('hint')).say, help: () => scene.help,
  /** Whether an agent writes the sessions in the folder `home`, which one program at a time may do; and a folder that is free. */
  talking: (home = SESSIONS) => talks().some(w => w.sessions === home && (w.chat.busy || w.due)) || in_terminal(home),
  beside() { for (let i = 1; ; i++) if (!tab.talking(`${SESSIONS}/beside-${i}`)) return `${SESSIONS}/beside-${i}`; },
  /** What acts at the desktop for a program, an app, or a page that leads elsewhere, as an agent may: whoever takes it ends it. */
  hand() { const agent = tab.agent(null, null); agent.quiet = true; working(); return agent; },
  /** Sends the words of `quote` to the chat with `remark`; without one, they wait there for what the person writes next. `terminal` ran the line, which the person `typed`, or a script did. */
  async comment(quote, remark, terminal, typed = true) {
    if (!(await cosmic('hello')).models.length) throw new Error('no model has a key yet: cosmic key openrouter');
    const at = document.activeElement, w = talk_on() ?? chat();
    // A long word is no word, and slow to look for keys in.
    quote.words = bare(quote.words.replace(/\S{200,}/g, '…'));
    if (remark) { at?.focus({preventScroll: true}); front(w); return tab.tells(w.id, noted([{...quote, remark}]).trimEnd(), typed); }
    w.chat.adds(quote);
    // The person may type elsewhere by now.
    if (at !== terminal.input || at.value) at?.focus({preventScroll: true});
  },
  /** Says `text` to the agent of the window `id`: as the person's word where they typed the line, and not where a script did. */
  tells(id, text, typed) {
    const w = talks().find(w => w.id === id);
    if (!w) throw new Error(`window ${id} has no agent to talk with; desk agents lists those that have`);
    desk.sayable(text, w); if (!typed) unasked++;
    return typed ? w.chat.say(text, false, true) : w.chat.say(`From a line in a terminal:\n\n${text}`, true);
  },
  /** Sends the notes that wait for the agent of the window `id`, or for the one agent that has some, and gives their number. */
  async sends(id) {
    const all = talks().filter(w => w.chat.notes.length && (id === undefined || w.id === id));
    if (all.length !== 1) throw new Error(all.length ? `notes wait in more windows than one: send ${all.map(w => w.id).join(', or send ')}` : `no notes wait${id === undefined ? '' : ` in window ${id}`}`);
    const [w] = all, {length} = w.chat.notes;
    if (!(await cosmic('hello')).models.length) throw new Error('no model has a key yet: cosmic key openrouter');
    desk.asked(); desk.sayable(w.chat.draft(), w); w.chat.say('').catch(error => note(error.message));
    return length;
  },
  install: () => install(), edit: (path, at) => edit(path, undefined, true, at), window: name => open(name),
  agent: (terminal, talk) => { const agent = new Agent(++agent_count, desk, asker, terminal, talk); agents.set(agent.id, agent); return agent; },
};
/** What the shell of `agent`'s terminal may ask of the tab: no more than the agent itself. */
function lent(agent) {
  return {help: tab.help, files: tab.files, colors: tab.colors, locked: tab.locked, meant: tab.meant, window: name => agent.act('open', {what: name}), edit: (path, at) => edit(path, undefined, false, at), open: what => agent.act('open', {what})};
}

/** Where the first chat and the terminals keep the sessions of agents. */
const SESSIONS = '/home/tab/.local/share', in_terminal = home => [...agents.values()].some(agent => agent.terminal && agent.sessions === home);
const events = new Events();
events.heard = event => { if (event.what === 'opened' || event.what === 'closed') { shows(); notes_shown(); lays(); } };
/** Tells the programs the files of each window (windows.js). */
function shows() {
  const files = ['ctl', 'body', 'settings'], talks = [...files, 'session'], open = [...talks, 'in', 'draft'];
  kernel.shows([...[...windows.values()].map(w => [w.id, talked_in(w) ? open : files]), ...[...closed].map(([id, {kind}]) => [id, kind === 'chat' ? talks : files])]);
}
const hosts = new Hosts((name, value) => tab.secret(name, value));
const kernel = new Kernel(cosmic, COSMIC);
// What `cosmic lsp` says in the editors: read once somebody types in one, or points at it.
let language;
const languages = () => language ??= import('./language.js').then(({Language}) => languages.made = new Language((words, how) => kernel.start(words, how), () => [...kernel.files.keys()], async text => { const page = new DOMParser().parseFromString(await rendered(text), 'text/html').body; for (const link of page.querySelectorAll('a')) link.replaceWith(...link.childNodes); return [...page.childNodes]; }, text => note(text)));
kernel.hand = () => tab.hand();
kernel.changed = (path, from) => { languages.made?.touched(path); if (path === RULES) rules = rule(); if (path === DEFAULTS) { offered = null; layouts(); for (const w of windows.values()) { w.lists?.(); tagged(w).catch(error => note(error.message)); } } for (const w of [...running(), ...ahead.values()]) if (!path.startsWith('.') || w.path === path) w.follows?.(path, from); if (!path.startsWith('.')) { events.tell('file', {path}); if (own_name(path)) unready(); ready_soon(); } if (path === MARKS) pen.fresh(); if (path === LOOK) dressed().then(({problems}) => problems.forEach(one => note(`${LOOK}: ${one}`)), error => note(error.message)); changed(path).catch(error => note(error.message)); };


// --- the store, and the passkey that may lock it ------------------------------------------------
// The store is encrypted from the start, by a key that is random. That lies beside it, until the passkey seals it: the passkey's PRF
// gives a secret that only it can make, which wraps the key. So a lock, or its end, changes one small file.
// A password manager's extension may answer for the browser, and hand its bytes over in another form: only one that can
// be read in one way is taken.
const FORM = {
  bytes(value) {
    if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength).slice();
    if (Object.prototype.toString.call(value) === '[object ArrayBuffer]') return new Uint8Array(value).slice();
    if (typeof value === 'string' && /^[\w+/-]+={0,2}$/.test(value)) try { return from64(value.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/, '').replace(/^.*$/, text => text.padEnd(Math.ceil(text.length / 4) * 4, '='))); } catch { return null; }
    if (value && typeof value === 'object') {
      if (value.type === 'Buffer' && Array.isArray(value.data)) value = value.data;
      const all = Array.isArray(value) ? value : Object.keys(value).every((key, i) => key === String(i)) ? Object.values(value) : [];
      if (all.length && all.every(byte => Number.isInteger(byte) && byte >= 0 && byte < 256)) return Uint8Array.from(all);
    }
    return null;
  },
  /** What `value` is, with nothing of what it holds. */
  name(value) {
    const kind = Object.prototype.toString.call(value).slice(8, -1);
    return `${kind}, ${typeof value === 'object' ? `${value.byteLength ?? value.length ?? Object.keys(value).length} parts` : `${String(value).length} long`}`;
  },
};
const Lock = {
  /** Ends what the browser asks now. */
  over: new AbortController(),
  salt: encoder.encode('tab: the key of the store, 1'),
  async wrap(secret, use) {
    const base = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveKey']);
    return crypto.subtle.deriveKey({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: encoder.encode('tab wrap 1')}, base, {name: 'AES-GCM', length: 256}, false, [use]);
  },
  async secret(id, signal) { return (await this.ask(id, signal)).secret; },
  /** What the passkey `id` gives, or with none, the one that the person chooses: that, and which one it was. */
  async ask(id, signal = this.over.signal) {
    const got = await navigator.credentials.get({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)), rpId: location.hostname,
      allowCredentials: id ? [{type: 'public-key', id}] : [], userVerification: 'required', extensions: {prf: {eval: {first: this.salt}}}}});
    const found = got.getClientExtensionResults().prf?.results?.first;
    if (!found) throw new Error('This passkey cannot make a key (no PRF). Another browser or passkey may.');
    const secret = FORM.bytes(found);
    if (secret?.length !== 32) throw new Error(`This passkey's answer has a form that this page does not know (${FORM.name(found)}).`);
    return {id: id ?? FORM.bytes(got.rawId) ?? FORM.bytes(got.id), secret};
  },
  async make(signal) {
    const made = await navigator.credentials.create({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)),
      rp: {id: location.hostname, name: 'cosmic'}, user: {id: crypto.getRandomValues(new Uint8Array(16)), name: 'cosmic', displayName: 'cosmic'},
      pubKeyCredParams: [{type: 'public-key', alg: -7}, {type: 'public-key', alg: -8}, {type: 'public-key', alg: -257}],
      authenticatorSelection: {residentKey: 'preferred', userVerification: 'required'}, extensions: {prf: {}}}});
    const id = FORM.bytes(made.rawId) ?? FORM.bytes(made.id);
    try {
      // One that answers for the browser may not have heard that this is over.
      signal.throwIfAborted();
      if (!id) throw new Error(`The new passkey's name has a form that this page does not know (${FORM.name(made.rawId)}).`);
      // Asked the way an unlock will ask, not taken from the answer above: what is locked with it can then be opened.
      const secret = await this.secret(id, signal);
      return {secret, lock: await this.seal(id, secret)};
    } catch (error) {
      // Nothing uses the passkey: its keeper may drop it.
      if (id) PublicKeyCredential.signalUnknownCredential?.({rpId: location.hostname, credentialId: to64(id).replace(/\+/g, '-').replace(/\//g, '_').replace(/=/g, '')}).catch(() => {});
      throw error;
    }
  },
  /** The lock that `secret`, of the passkey `id`, opens. */
  async seal(id, secret) {
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt({name: 'AES-GCM', iv}, await this.wrap(secret, 'encrypt'), keep.key);
    return {id: to64(id), iv: to64(iv), sealed: to64(new Uint8Array(sealed))};
  },
  /** The store's key. */
  async open() {
    const {id, iv, sealed} = keep.lock;
    const wrap = await this.wrap(await this.secret(from64(id)), 'decrypt');
    return new Uint8Array(await crypto.subtle.decrypt({name: 'AES-GCM', iv: from64(iv)}, wrap, from64(sealed)));
  },
};
const ELSEWHERE = 'This page is open in another tab. Close that tab, then load this one again.';
let started, failed, held;
/** Takes the store for this tab, until it closes: false where another tab has it. */
function hold() {
  return held ??= new Promise(done => navigator.locks.request(BASE, {ifAvailable: true}, lock => {
    done(!!lock);
    if (!lock) held = null;
    return lock && new Promise(() => {});
  }));
}
/** Opens the store in use, and resolves once cosmic runs. `make` has it made first. */
function start(make) {
  const mine = worker = new Worker(beside('worker.js'), {type: 'module'});
  mine.onmessage = ({data}) => {
    if (mine !== worker) return;
    if (data.event) return on[data.event]?.(data);
    const [done, fail, what, began] = asked.get(data.id) ?? [];
    asked.delete(data.id);
    if (what && what !== 'measured') Measure.time('ask', what, performance.now() - began, !data.ok);
    if (data.ok) done?.(data.value); else fail?.(new Error(data.error));
  };
  mine.onerror = event => { if (mine === worker) on.broken({why: event.message || 'the worker did not start'}); };
  return new Promise((done, fail) => {
    started = done; failed = fail;
    COSMIC.start(mine, {pool: keep.pool, key: keep.key, make, ca: LOCAL ? localStorage['tab-os.test-ca'] : undefined, store: LOCAL ? localStorage['tab-os.test-store'] : undefined}).then(() => {
      if (mine !== worker) COSMIC.stop(mine);
    }, error => { if (mine === worker) halt(); fail(error); });
  }).finally(() => { started = () => {}; failed = null; });
}
let changing = null;
function busy() {
  if (talks().some(w => w.chat.busy)) throw new Error('an agent works in a chat: stop it first');
  for (const w of talks()) w.chat.leave();
  for (const {words, shell, agent} of kernel.live) if (!shell && !agent?.page?.rest) throw new Error(`\`cosmic ${words[0] ?? ''}\` runs in another terminal: end it first`);
  // The terminal that asks is one that is not at its prompt.
  if ([...windows.values()].filter(w => w.terminal && !w.terminal.idle).length > 1) throw new Error('something runs in another terminal: end it first');
}
/** Does `work`, which copies the store, alone. */
async function change(work) {
  if (changing) throw new Error('another terminal downloads');
  busy();
  let over; changing = new Promise(done => { over = done; });
  const apps = running().filter(w => w.rest); unready();
  // One whose window was closed may still write what it was to keep.
  try { await Promise.all([...apps.map(w => w.rest()), ...[...kernel.live].filter(one => one.agent?.page?.rest && !one.shell).map(one => one.done)]); await kernel.saving; return await work(); } finally { changing = null; over(); for (const w of apps) if (w.node.isConnected) w.draws(); ready_soon(); }
}
let turning = Promise.resolve();
/** Has `lock` hold the store's key from now on, or null, for the key as it is. One change at a time. */
const relock = lock => turning = turning.catch(() => {}).then(async () => {
  if (!lock === !keep.lock) throw new Error('another terminal changed the lock');
  const {left} = await cosmic('relock', {pool: keep.pool, ...(lock ? {name: 'lock', text: JSON.stringify(lock), other: 'key'} : {name: 'key', text: to64(keep.key), other: 'lock'})});
  // What was asked for holds as soon as its file is written.
  keep.lock = lock;
  if (!lock && left) throw new Error(`the lock could not be erased (${left}): the next load of the page may still ask for your passkey`);
  if (left) throw new Error(`this tab is locked now, but the open key could not be erased (${left}): load the page again, which tries it once more`);
});
/** Removes the stores but `but`, each whole or not at all, and what another version of the page kept, where nothing holds it. */
async function clear(but) {
  const root = await navigator.storage.getDirectory(), names = [];
  for await (const [name] of root.entries()) if (name !== but) names.push(name);
  for (const name of names) for (let left = 50; ; left--) {
    try { await root.removeEntry(name, {recursive: true}); break; } catch (error) {
      if (error.name === 'NotFoundError' || !STORE.test(name)) break;
      if (left === 0) throw new Error('The files are in use and were not erased: ' + ELSEWHERE);
      await new Promise(done => setTimeout(done, 100));
    }
  }
}
let leaving = false;
async function erase() {
  if (!await hold()) throw new Error(ELSEWHERE);
  halt();
  Measure.forget(); await clear(); localStorage.clear(); leaving = true;
  location.reload();
}
/** Goes on as the tab was left: on its tailnet, where it was on one. */
async function resume() {
  const was = await cosmic('hello');
  if (!was.control || !was.name || was.down) return;
  join(was.control, was.control_key, was.name).catch(error => note(error.message));
}
/** What stands before the desktop: a lock, or a stop. */
function splash(title, text, act, does, more = false) {
  covered('gate', true); $('gate').hidden = false; heaven.open(hurry);
  $('title').textContent = title; $('note').textContent = text;
  $('act').textContent = act; $('act').onclick = does; $('act').hidden = !act; $('over').hidden = !more;
}
/** Keeps what is typed in the editors before another desktop comes, or fails where one has too much for that. */
async function typed_kept() {
  for (const {writing} of [...closed.values()]) await writing;
  for (const w of windows.values()) if (too_long(w)) throw new Error(`${named(w)} has text that is not saved: save it first`);
  await keepShape();
}
/** The time here, as the end of a folder's name. */
function stamp() {
  const now = new Date(), two = number => String(number).padStart(2, '0');
  return `${now.getFullYear()}-${two(now.getMonth() + 1)}-${two(now.getDate())}-${two(now.getHours())}${two(now.getMinutes())}${two(now.getSeconds())}`;
}
/** Tells the person what the store put aside, in the first terminal, or once there is one. */
let untold = '';
function put_aside(said) {
  if (!said) return;
  note(said.trim());
  const w = [...windows.values()].find(w => w.main);
  if (w) w.terminal.say(said, 'hint'); else untold += said;
}
let deciding = null;
/** Has the person say which desktop goes on, this one or the one that another device saved. `begun` is whether this one is open already. */
function elsewhere(news, begun = true) {
  return deciding ??= (async () => {
    const {choose} = await import('./carry.js');
    await choose(news, async theirs => {
      if (begun && theirs && reporting?.()) throw new Error('Your words on auto mode are not sent yet: press Escape, and send or close them first.');
      const reload = begun && theirs, settle = () => cosmic('store', {what: 'settle', theirs, reload, stamp: stamp()});
      if (!reload) { const {aside, said} = await settle(); if (aside.length) await kernel.next(() => kernel.told(aside)); return put_aside(said); }
      await change(async () => { await typed_kept(); await settle(); leaving = true; });
      location.reload();
    });
  })().catch(error => note(error.message)).finally(() => { deciding = null; });
}
const looked = news => { put_aside(news.said); if (news.newer) return elsewhere(news); };
/** Asks the store, and has the person say which one goes on where it has another. */
const ask_elsewhere = () => cosmic('store', {what: 'look'}).then(looked).catch(error => note(error.message));
/** Whether another device saved this desktop since, where it is stored: that one goes on if nothing changed here, and else the person says which. */
async function followed() {
  const look = cosmic('store', {what: 'look'}), news = await Promise.race([look, new Promise(done => setTimeout(done, 2500))]);
  // No start waits longer for the network.
  if (!news) return void look.then(looked).catch(error => note(error.message));
  put_aside(news.said);
  if (!news.newer) return;
  if (news.changed) return elsewhere(news, false);
  // A slow network keeps nobody out: after a while what is here goes on, and the person is asked.
  let late; const settling = cosmic('store', {what: 'settle', theirs: true, stamp: stamp()}); settling.catch(() => {});
  const end = new Promise(done => { late = setTimeout(done, 10_000, true); });
  try {
    const got = await Promise.race([settling, end]);
    if (got !== true) put_aside(got.said);
    else if ((await cosmic('store', {what: 'stay'})).stopped) setTimeout(() => elsewhere(news), 0);
    else put_aside((await settling).said);
  } finally { clearTimeout(late); }
}
async function desktop(make) {
  await start(make); kernel.keeps(keep.pool, keep.key);
  if (carried()) await arrive();
  await followed().catch(error => note(error.message));
  $('gate').hidden = true; covered('gate', false);
  const all = rest();
  all.catch(() => {});
  scene = await cosmic('story', {about: 'arrive', name: NAME}); open_said = await word('open');
  document.title = scene.title; if (scene.why) note(scene.why); heaven.light(scene.lit);
  navigator.storage.persist?.().catch(() => {});
  setInterval(() => wall().catch(error => note(error.message)), 5000);
  Measure.reached('story'); await lingered; Measure.reached('lingered'); await back(); heaven.open(hurry); if (!ASKS) localStorage['galaxy.seen'] = 'yes';
  painted().catch(error => note(error.message));
  if (scene.back) [...windows.values()].find(w => w.main)?.terminal.say(scene.back, 'hint');
  if (untold) { [...windows.values()].find(w => w.main)?.terminal.say(untold, 'hint'); untold = ''; }
  setInterval(() => keepShape().catch(error => note(error.message)), 2000);
  addEventListener('visibilitychange', () => {
    if (document.hidden) keepShape().then(() => cosmic('store', {what: 'save'})).catch(() => {});
    else { ready_soon(); ask_elsewhere(); }
  });
  await resume();
  // Loaded again, this is the desktop. What a link brings is answered in place of the window.
  if (ASKS) history.replaceState(history.state, '', '/' + location.search + location.hash);
  if (ASKS && !invited()) ask_here().catch(error => note(error.message));
  invitations(() => invite().catch(error => note(error.message)));
  // For the owner of the store, and for who asked for an invite. One that does not answer is no news.
  cosmic('store', {what: 'feedback'}).then(({said}) => { if (said) shellWindow().terminal.say(said, 'hint'); }).catch(() => {});
  if (carried() && (await tab.secret('carried')).value !== carried()) {
    shellWindow().terminal.say('This cosmic carries another desktop than the one you see.\nTo see that one, stop the program and start it at another port: sh my-cosmic desktop --listen 127.0.0.1:8089\n', 'hint');
    await tab.secret('carried', carried()).catch(error => note(error.message));
  }
  // After the command line has loaded, so that nothing is loaded twice.
  all.then(() => { loaded = true; ready_soon(); ruled(); return kept(); }).catch(error => note(error.message));
}
/** Whether a link's question waits for its answer, or for the tailnet. */
let asking = false;
/** Asks whether to join the tailnet that a link brought a key for: whoever made the link may be anyone. */
async function invite() {
  // Whoever opened this page may change its address: the question on the screen stays the one that is answered.
  if (asking) { try { invitation(); } catch { /* It is dropped all the same. */ } return note('A second link was not used: one is being answered.'); }
  if (invited_to_store()) return keep_here();
  const was = await cosmic('hello'), w = show('invitation', 'Join a tailnet?', 520, 360);
  const say = (...words) => { w.body.replaceChildren(...words.map(one => el('p', one, {className: 'empty'}))); };
  let link;
  try { link = invitation(); } catch (error) { return say(`The link that opened this page cannot be used: ${error.message}.`); }
  if (!link) return;
  if (joining && !was.control) return say('This tab is joining a tailnet already. The link that opened this page was not used.');
  if (was.control) return say(`This tab is a machine of ${new URL(was.control).host} already. The link that opened this page was not used.`, 'To use it, type `cosmic tailscale logout`, then open the link again.');
  const host = new URL(link.server ?? TAILSCALE).host;
  say(`The link that opened this page wants to add this tab to the tailnet, a private network, that ${host} controls.`,
    ...(link.server && link.server !== TAILSCALE ? [] : ['That is Tailscale itself. The link does not say whose tailnet it is.']),
    'Its owner and its machines will see this tab as a machine named "cosmic", and the names you open there lead where its owner says. They do not see your files unless you serve them.',
    'Join only if you know who gave you the link.', ...(tab.unsealed() ? ['A passkey seals what this tab keeps, the key of its machine first. A lost passkey means lost files.'] : []));
  const no = el('button', 'Do not join', {className: 'main', onclick: () => { w.node.querySelector('.close').click(); }});
  // Not at once: a click that was on its way when the page came to the front is no answer.
  const bare = !tab.unsealed(), yes = el('button', bare ? `Join ${host}` : 'Join, sealed by a passkey', {disabled: true}), without = bare ? [] : [el('button', 'Join without one', {disabled: true})], tools = el('div', null, {className: 'answers'});
  const over = new AbortController(), {signal} = over;
  let timer;
  const settle = () => { clearTimeout(timer); const both = [yes, ...without], set = off => { for (const one of both) one.disabled = off; }; set(true); if (!document.hidden && document.hasFocus()) timer = setTimeout(set, 1000, false); };
  addEventListener('focus', settle, {signal}); addEventListener('blur', settle, {signal}); document.addEventListener('visibilitychange', settle, {signal});
  asking = true; covered('invite', true); settle();
  const go = async seal => {
    // Without the passkey that was asked for, nobody joins.
    if (seal && !tab.locked()) {
      say('Your browser asks twice: to make a passkey, then to use it.');
      try { await tab.lock(); } catch (error) {
        if (link) { say(`This tab is not sealed, and has not joined: ${error.message}`); yes.textContent = 'Try the passkey again'; w.body.append(tools); settle(); }
        return;
      }
    } else if (!bare && !seal) await tab.leave_open();
    if (!link) return;
    const {key, server = TAILSCALE, control} = link; link = null;
    const clean = error => String(error.message).replaceAll(key, 'the key');
    over.abort(); clearTimeout(timer);
    let gone = false;
    const close = 'To close this window gives it up.';
    w.gone = () => { gone = true; asking = false; covered('invite', false); tab.down().catch(() => {}); };
    say(`Joining ${host}… ${close}`);
    try {
      const me = await tab.up({control: server, key: server === TAILSCALE ? undefined : control, auth: key, login: url => { say(`${host} wants more than the key: sign in and approve this tab. ${close}`); w.body.append(el('a', url, {href: url, target: '_blank', rel: 'noopener noreferrer', className: 'empty'})); }});
      say(`This tab is ${me.dns.replace(/\.$/, '') || me.name}, ${me.address}.`, '`cosmic tailscale logout` takes it off again.'); if (windows.get('invitation') === w) open('machines');
    } catch (error) { say(`The tab did not join: ${clean(error)}`); }
    if (!gone) { asking = false; covered('invite', false); w.gone = undefined; }
  };
  w.gone = () => { link = null; asking = false; covered('invite', false); over.abort(); clearTimeout(timer); if (!bare) tab.unask(); };
  yes.onclick = () => go(!bare); for (const one of without) one.onclick = () => go(false);
  tools.append(no, yes, ...without); w.body.append(tools); no.focus();
}
/** `cosmic store ask` in a window: words for the owner of the store, who alone can read them. */
async function ask_here() {
  const w = show('ask', 'Ask for an invite', 520, 460), say = text => w.body.replaceChildren(el('p', text, {className: 'empty'})), given = {words: ['store', 'ask']};
  const first = await tab.store(given).catch(error => ({text: `You cannot ask now: ${error.message}`}));
  if (!first.question) return say(first.text);
  say('Your desktop can be kept for your other devices, sealed so that nobody else reads it. There is little room yet, so it takes an invite.');
  const words = el('textarea', null, {className: 'words', rows: 5, maxLength: 4000, placeholder: first.question.trim()}), wrong = el('p', '', {className: 'empty'}), send = el('button', 'Send, sealed', {className: 'main'}), tools = el('div', null, {className: 'answers'});
  send.onclick = async () => {
    send.disabled = true;
    try {
      let got = await tab.store({...given, typed: words.value});
      if (got.question) got = await tab.store({...given, typed: 'yes', held: got.held});
      say(got.text);
    } catch (error) { wrong.textContent = `That did not work: ${error.message}`; send.disabled = false; }
  };
  tools.append(send); w.body.append(words, el('p', 'Only the owner of the store can read it. The server notes your network address for a day, to limit how often one asks. This desktop tells you once you are invited.', {className: 'empty'}), wrong, tools); words.focus();
}
/** Whether a report that is open has words of the person's that are not sent. */
let reporting = null;
/** Has the person tell the owner of the store that auto mode was wrong, over all windows, where no agent reads, moves or styles it. All that goes
 *  stands in its field, where the person writes, and cuts what they keep to themselves: what it said of `does`, and, where they add them, their
 *  `request` and the agent's `code`. */
function report_judge({does, answer, why, request, code}) {
  const short = text => { const bytes = encoder.encode(text); return bytes.length > REPORT_MOST ? decoder.decode(bytes.slice(0, REPORT_MOST)).replace(/\uFFFD+$/, '') + '\n…' : text; };
  // The host is what it is about, and stays though it may look like a key.
  const host = /(?:connect to |:\/\/(?:[^/\s@]*@)?)(\[[^\]\s]*\]|[^/\s:]+)/.exec(does)?.[1], safe = text => host ? text.split(host).map(bare).join(host) : bare(text);
  const begins = 'What should it have done?\n', first = short(`${begins}\n\nAuto mode ${{yes: 'let the agent', no: 'refused to let the agent'}[answer] ?? 'asked before the agent could'} ${safe(does)}.\nIts reason: ${safe(why)}`);
  const box = el('dialog', undefined, {id: 'carry'}), words = el('textarea', first, {className: 'words', rows: 10, maxLength: REPORT_MOST}), said = el('p', undefined, {role: 'status'}), tools = el('div', undefined, {className: 'answers'});
  const send = el('button', 'Send, sealed', {className: 'main', disabled: true}), shut = el('button', 'Close', {onclick: () => leaves() && box.close()});
  const more = [['Add what I asked for', 'I asked for', request], ["Add the agent's code", "The agent's code", code]].filter(([, , text]) => text).map(([says, head, text]) => {
    const button = el('button', says, {onclick: () => { button.hidden = true; sure = false; words.value += `\n\n${head}:\n${safe(short(text))}`; words.scrollTop = words.scrollHeight; }});
    return button;
  });
  let sure = false, sends = false, warned;
  /** Whether it may close: words of theirs go at the second try alone. */
  const leaves = () => {
    if (sends) return false;
    if (sure || !reporting?.()) return true;
    sure = true; said.textContent = 'This is not sent. Close it again to drop it.';
    return false;
  };
  const wait = is => { sends = is; sure = false; words.readOnly = is; for (const one of [send, shut, ...more]) one.disabled = is; };
  send.onclick = async event => {
    const held = words.value;
    if (!event.isTrusted || event.detail > 1 || !held.trim()) return;
    if (safe(held) !== held && warned !== held) { warned = held; said.textContent = 'This may hold a key or a password. It is not sent yet. If it holds none, press again.'; return; }
    wait(true); said.textContent = 'One moment.';
    let text;
    try {
      ({text} = await tab.store({words: ['feedback'], typed: 'short', held}));
      words.remove(); send.remove(); for (const one of more) one.remove();
    } catch (error) { text = `That did not work: ${error.message}`; }
    wait(false); said.textContent = text;
    // The browser may have closed it meanwhile.
    if (!box.isConnected && box.contains(words)) shows();
  };
  words.oninput = () => { sure = false; };
  box.addEventListener('cancel', event => { if (!leaves()) event.preventDefault(); });
  const shows = () => { covered('report', true); reporting = () => box.contains(words) && words.value !== first; document.body.append(box); box.showModal(); };
  box.addEventListener('close', () => { box.remove(); covered('report', false); reporting = null; });
  tools.append(...more, shut, send);
  box.append(el('h1', 'Was auto mode wrong?'), el('p', 'This goes to the owner of the store, and only they can read it. The server sees your invite, the time and the size. Change the text, or cut what you do not want to send.'), words, tools, said);
  shows(); words.focus(); words.setSelectionRange(begins.length, begins.length); words.scrollTop = 0;
  // A press that was on its way when it came up sends nothing.
  setTimeout(() => { if (!sends) send.disabled = false; }, 1000);
}
/** Offers to store the desktop, with the invite that a link brought: `cosmic store on` with its code. */
async function keep_here() {
  asking = true;
  const w = show('invitation', 'Keep your desktop?', 520, 340), say = (...words) => w.body.replaceChildren(...words.map(one => el('p', one, {className: 'empty'}))), over = () => { asking = false; w.gone = undefined; };
  let gone = false, link;
  w.gone = () => { gone = true; asking = false; tab.unask(); };
  try { link = invitation(); } catch (error) { over(); return say(`The link that opened this page cannot be used: ${error.message}.`); }
  if ((await cosmic('store', {what: 'stands'})).on) { over(); return say('This desktop is stored already. The link that opened this page was not used.'); }
  if (gone) return;
  const given = {words: ['store', 'on'], typed: link.code}, no = el('button', 'Not now', {onclick: () => { w.node.querySelector('.close').click(); }}), yes = el('button', 'Keep it, with a passkey', {className: 'main', disabled: true}), tools = el('div', null, {className: 'answers'});
  yes.onclick = async () => {
    say('One moment…');
    try {
      let got = await tab.store(given);
      if (got.passkey && !gone) { say(got.text); given.secret = to64((await tab.passkey(got.passkey)).secret); if (!gone) got = await tab.store(given); }
      // What was closed half way goes no further, and what ended then is told all the same.
      if (gone) return given.secret && !got.passkey ? note(got.text) : undefined;
      say(got.text); over();
    } catch (error) { if (gone) return given.secret ? note(`Your desktop may not open elsewhere yet: ${error.message}. \`cosmic store\` says how it stands.`) : undefined; delete given.secret; yes.textContent = 'Try again'; say(`That did not work: ${error.message}`); w.body.append(tools); }
  };
  say('You are invited to keep this desktop: its files, keys and windows are saved as you work, and your passkey opens it on your other devices.',
    'It is sealed on this device, so nobody else can read it, not even the server. A lost passkey means lost files.',
    'If you have a stored desktop on another device already, type `cosmic store open` in the terminal instead.');
  // Not at once, as an answer that was on its way is none.
  tools.append(no, yes); w.body.append(tools); no.focus(); setTimeout(() => { yes.disabled = false; }, 1000);
}
$('over').onclick = () => {
  if ($('over').dataset.sure) return erase().catch(error => { $('note').textContent = error.message; });
  $('over').dataset.sure = 'yes'; $('over').textContent = 'Erase the keys and files?';
};

// --- as an app --------------------------------------------------------------------------------
/** The browser's offer to install the page, where it makes one. */
let offer = null;
addEventListener('beforeinstallprompt', event => { event.preventDefault(); offer = event; });
addEventListener('appinstalled', () => { offer = null; });
const alone = () => matchMedia('(display-mode: standalone), (display-mode: window-controls-overlay)').matches || navigator.standalone === true;
/** Whether this is the app with a title bar that the browser can take away. */
const barred = () => alone() && navigator.windowControlsOverlay?.visible === false;
async function install() {
  if (barred()) return 'This is the app already. If its title bar has a small arrow, that takes the bar away, and the sky goes up to the edge.';
  if (alone()) return 'This is the app already.';
  // Safari erases what a page has kept after seven days of use in which nobody was there; an installed app is spared.
  if (IOS) return 'Tap Share, then "Add to Home Screen". The app there begins empty: it has files of its own. It keeps them, and Safari may erase those of this tab after a week without a visit.';
  if (!offer) return 'Your browser does this from its own menu: "Install" in Chrome and Edge, "Add to Dock" or "Add to Home Screen" in Safari.';
  const asked = offer; offer = null;
  await asked.prompt();
  return (await asked.userChoice).outcome === 'accepted' ? 'It has a window of its own now, with the same files, and starts with no network.' : 'It stays in this tab.';
}
/** Keeps this version for a start with no network: see sw.js. Only a published page has versions. */
async function kept() {
  if (!navigator.serviceWorker || !VERSION) return;
  const registered = await navigator.serviceWorker.register(new URL('../sw.js', import.meta.url), {updateViaCache: 'none'});
  // Asked for on each start, so that one that is to end does so then.
  await registered.update().catch(() => {});
  // One that is new takes over first: the one before may not know how this version is kept.
  const next = registered.installing ?? registered.waiting;
  if (next) await new Promise(done => { const look = () => { if (/^(activated|redundant)$/.test(next.state)) done(); }; next.addEventListener('statechange', look); look(); });
  (await navigator.serviceWorker.ready).active.postMessage({keep: VERSION});
}

// --- what a reload brings back -----------------------------------------------------------------
/** The windows as they stand, from the back to the front, with what their terminals show. */
function shape() {
  // What an agent opened ends with it, or was its drawing: neither comes back as the person's.
  const all = stack().reverse().filter(w => !w.agent || w.app).map(record);
  return JSON.stringify({name: NAME, all: [...later, ...skipped.filter(one => !all.some(({key, app, page}) => one.app ? app === one.app : one.page ? page?.url === one.page.url : key === one.key)), ...all, ...devices.filter(({key}) => !windows.has(key)), ...[...closed.values()].flatMap(({writing, whole}) => writing ? [whole] : [])]});
}
/** What brings `w` back, but for the text of an editor that was saved. */
function record(w) {
    const {left, top, width, height} = w.node.style, one = {key: w.key, id: w.id, at: [left, top, width, height], wide: w.node.classList.contains('wide'), ...(layout === 'columns' && w.at ? {across: w.at.across} : {})};
    if (w.terminal) Object.assign(one, w.terminal.kept(), {ran: !w.terminal.idle});
    if (w.app) one.app = w.file; else if (w.past?.length) one.page = w.past.at(-1);
    if (w.chat && !w.terminal) one.name = w.name;
    if (w.chat && !w.terminal && w.chat.unsent(false)) one.draft = w.chat.unsent(false);
    if (w.chat?.notes.length) one.notes = w.chat.notes.map(({range, ...note}) => note);
    if (w.label) one.label = w.label;
    // What a chat was set to is its session's once it has answered.
    const chosen = {...(w.chat && !w.terminal ? {...(w.chosen?.tag === undefined ? {} : {tag: w.chosen.tag}), ...(w.chat.picked ? {model: w.chat.picked} : {})} : w.chosen)}; if (Object.keys(chosen).length) one.chosen = chosen;
    // A part of one would be saved over the whole.
    const draft = w.unkept?.(); if (draft !== undefined && !too_long(w)) one.draft = draft;
    return one;
}
/** Where the window `id` keeps what is its own: the sessions of its agent, the question that one waits with, and, once it is closed, what it showed. */
const home_of = id => `.local/share/windows/${id}/`, shut_file = id => home_of(id) + 'closed.json';
/** Where a program finds the sessions of the agent of the window `id`. */
const sessions_of = id => `/home/tab/.local/share/windows/${id}`;
/** The windows that were closed and held something of their own, by their ids: what `record` has of each but its texts, with its kind, its title and
 *  when it was `closed`. Its file has the texts too. `closed_read` ends once those of earlier starts are here. */
const closed = new Map();
let closed_read = Promise.resolve();
/** Whether the text of `w` that is not saved is not kept with the window either: it is of no file, or has more letters than this. */
const DRAFT_MOST = 1 << 20, too_long = w => w.unkept?.()?.length > (w.path === undefined ? 0 : DRAFT_MOST);
const files_of = async id => (await cosmic('files')).files.map(({path}) => path).filter(path => path.startsWith(home_of(id)));
const row_of = ({text, past, entered, draft, body, ...row}) => row;
/** What the file of the closed window `id` says. Any program may have written it, so it opens no site and no app, and takes no other window's id. */
function read_closed(id, bytes) {
  const one = JSON.parse(decoder.decode(bytes)), words = all => Array.isArray(all) && all.every(part => typeof part === 'string');
  const good = {chat: /^chat/, terminal: /^terminal /, editor: /^edit ./}[one?.kind]?.test(one.key) && words(one.at) && one.at.length === 4 && typeof one.title === 'string' && typeof one.closed === 'string' &&
    (one.kind !== 'terminal' || (words(one.past) && Array.isArray(one.text) && one.text.every(words)));
  if (!good) throw new Error('it is no closed window');
  const {app, page, notes, ...rest} = one;
  return {...rest, id};
}
/** Finds the closed windows, but for those that are `open` again. */
async function reads_closed(open) {
  for (const {path} of (await cosmic('files')).files) {
    const id = /^\.local\/share\/windows\/(\w+)\/closed\.json$/.exec(path)?.[1];
    if (!id) continue;
    used.add(id);
    try {
      if (open.has(id)) { if (!closed.has(id)) await kernel.remove(path); continue; }
      const one = read_closed(id, await kernel.bytes(path));
      if (one && !closed.has(id)) closed.set(id, row_of(one));
    } catch (error) { note(`${path}: ${error.message}`); }
  }
  shows();
}
/** Keeps what `w`, which closes, holds of its own: a talk, what was done in a terminal, or a text that is not saved. */
function puts_by(w) {
  if (w.lost) return;
  // Of a talk whose program did not start yet, only its files say whether there is one.
  const talked = w.chat?.id > 0 || (w.chat?.id === 0 && !w.terminal && (w.chat.busy || w.chat.sent.length > 0)), unsure = !!w.chat && w.chat.id === null, one = record(w), {id} = w;
  // Any program may write the file of a closed chat, so its notes, which are the person's word, stand in the message field, where all of them is seen.
  if (one.notes) { one.draft = w.chat.unsent(); delete one.notes; }
  if (w.agent || !(talked || unsure || one.draft !== undefined || w.terminal?.past.length)) return;
  const title = w.name ?? w.heading(), said = w.says(), whole = {...one, kind: w.kind(), title, closed: new Date().toISOString()};
  const keep = async () => {
    await kernel.saving;
    if (unsure && one.draft === undefined && !(await files_of(id)).length) { closed.delete(id); return shows(); }
    const {text: words} = await said;
    await kernel.write(shut_file(id), encoder.encode(JSON.stringify({...whole, body: bare(words)})));
    Object.assign(row, {writing: undefined, whole: undefined});
    note(`“${title}” is kept: open ${id}`);
  };
  // Until it is written, the desktop is kept as if the window were open. It is there again where that fails.
  const row = Object.assign(row_of(whole), {whole});
  closed.set(id, row);
  row.writing = keep().catch(error => { note(`“${title}” could not be kept: ${error.message}`); if (closed.delete(id)) return comes_back(whole); });
  // Once it is no longer among the open ones.
  Promise.resolve().then(keepShape).catch(error => note(error.message));
}
/** What the closed window `id` held, or null where its file was removed meanwhile. */
async function contents(id) {
  await closed.get(id)?.writing;
  const bytes = await kernel.bytes(shut_file(id));
  if (bytes) return read_closed(id, bytes);
  if (closed.delete(id)) shows();
  return null;
}
/** Opens the window of `one`, which was closed, with its id. */
async function comes_back(one) {
  const {id} = one, key = one.kind === 'chat' ? chat_key(free_chat()) : one.key;
  if (one.kind !== 'terminal') expected.set(key, id);
  if (one.kind !== 'editor') return void again({...one, key});
  // Its settings are there before its program asks for them.
  const opens = edit(key.slice('edit '.length), one.draft), w = windows.get(key); if (w) placedAs(w, one);
  await opens;
}
/** The window `id`, in front: one that is closed opens again. Null where there is none. */
async function reopened(id) {
  await closed_read;
  const row = closed.get(id);
  if (row) {
    const one = await contents(id), other = one?.kind === 'editor' && windows.get(one.key);
    if (other) throw new Error(`window ${other.id} holds ${one.title} too: close it first`);
    // Another may have opened it meanwhile.
    if (one && closed.get(id) === row) {
      closed.delete(id);
      try { await comes_back(one); } catch (error) { const w = [...windows.values()].find(w => w.id === id); if (w) { w.lost = w.sure = true; w.shut(); } closed.set(id, row); shows(); throw error; }
      keepShape().then(() => leaving || closed.has(id) || kernel.remove(shut_file(id))).catch(error => note(error.message));
    }
  }
  const w = [...windows.values()].find(w => w.id === id);
  if (w) front(w);
  return w ?? null;
}
/** Removes for good what the window `id`, which is closed, held. */
async function removes(id) {
  await closed_read;
  const row = closed.get(id);
  await row?.writing;
  closed.delete(id);
  try { await kernel.saving; const all = await files_of(id); if (all.length) await kernel.change([], all); } catch (error) { if (row) closed.set(id, row); throw error; } finally { shows(); }
}
let shaped = '';
/** The sites of a tailnet that were open, until it is there. */
const later = [];
/** What this start leaves out, and the next one has again. */
const skipped = [];
async function keepShape() {
  const now = shape();
  if (now === shaped || leaving || !worker) return;
  // Beside the keys, which a lock encrypts as well.
  await tab.secret('desk', now);
  shaped = now;
}
function placedAs(w, {at, across, wide, label, chosen}) {
  const desk = $('desk').getBoundingClientRect(), [left, top] = at.map(parseFloat);
  Object.assign(w.node.style, {left: Math.max(8, Math.min(left, desk.width - 120)) + 'px', top: Math.max(0, Math.min(top, desk.height - 60)) + 'px', width: at[2], height: at[3]});
  w.node.classList.toggle('wide', wide); stands_at(w); if (typeof across === 'number') w.at.across = across;
  if (label) w.labels(label);
  if (chosen) { w.chosen = {...chosen}; w.sets?.(); if (chosen.tag !== undefined) tagged(w); }
  return w;
}
/** Opens one window as it was. */
function again(one) {
  placing = true;
  try { return anew(one); } finally { placing = false; }
}
/** Whether windows come back to where they were, for which none makes room. */
let placing = false;
/** The editors of settings that were open, until the windows are there whose settings they show. */
const devices = [];
async function show_devices() {
  await Promise.all(devices.map(async one => {
    const path = one.key.slice('edit '.length), [, id] = DEVICE.exec(path);
    for (let left = 50; left && ![...windows.values()].some(w => w.id === id); left--) await new Promise(done => setTimeout(done, 200));
    // Behind the window that is in use by now.
    const top = stack()[0];
    try {
      placing = true; let opens; try { opens = edit(path, one.draft); } finally { placing = false; }
      const w = windows.get(one.key); if (w) { placedAs(w, one).node.style.zIndex = Math.max(0, height - 1); if (top) front(top); }
      await opens;
    } catch (error) { note(`${path}: ${error.message}`); }
    devices.splice(devices.indexOf(one), 1);
  }));
}
function anew(one) {
  if (one.app) { opened(one.app).then(w => placedAs(w, one)).catch(error => note(error.message)); return null; }
  if (one.page) return placedAs(browse(one.page.url, one.page.from, {id: one.id}), one);
  if (one.key.startsWith('terminal ')) return placedAs(shellWindow(true, one), one);
  if (one.key.startsWith('view ')) { view(one.key.slice(5)).then(() => { const w = windows.get(one.key), top = stack().find(other => other !== w); if (w) placedAs(w, one).node.style.zIndex = Math.max(0, height - 1); if (top) front(top); }).catch(error => note(error.message)); return null; }
  if (one.key.startsWith('edit ') && DEVICE.test(one.key.slice(5))) { devices.push(one); return null; }
  if (one.key.startsWith('edit ')) { edit(one.key.slice(5), one.draft).catch(error => note(error.message)); }
  else if (['machines', 'files', 'search', 'log', 'guide'].includes(one.key)) open(one.key); else if (/^chat( \d+)?$/.test(one.key)) { const talk = chat(Number(one.key.slice(5) || 1), one.name).chat, {text} = talk; for (const note of one.notes ?? []) talk.adds(note); if (one.draft) { text.value = one.draft; text.dispatchEvent(new Event('input')); } } else return null;
  return placedAs(windows.get(one.key), one);
}
/** Whether the tab is on no tailnet that a window of a site would wait for. */
const free = async () => { const {control, down} = await cosmic('hello'); return !control || down; };
/** Opens the windows that waited for a network, behind what is in use. */
function reopen() {
  const top = [...windows.values()].find(({node}) => node.classList.contains('front')), at = document.activeElement;
  if (later.length) trying().catch(() => {});
  for (const one of later.splice(0)) again(one).node.style.zIndex = 0;
  if (top) front(top);
  if (PHONE.matches && at !== document.activeElement && top?.node.contains(at)) at.focus({preventScroll: true});
}
/** Has each host asked for anew. */
function forget_hosts() { return hosts.forget(); }
/** Closes the windows of sites: the next network may be another's, and hears nothing of the sites of this one. */
function leaveSites() {
  later.length = 0;
  const forgotten = forget_hosts();
  skipped.splice(0, skipped.length, ...skipped.filter(one => !one.page || one.page.url.startsWith('tab:')));
  for (const w of [...windows.values()]) if (w.key.startsWith('site ') && (!w.past.length || !w.past.every(({url}) => url.startsWith('tab:')))) w.node.querySelector('.close').click();
  return Promise.all([keepShape(), forgotten]);
}
let tries = 0;
async function trying() {
  clearTimeout(trying.timer);
  trying.timer = setTimeout(() => tab.secret('trying', '').catch(() => {}), 6000);
  tries ||= 1 + Number((await tab.secret('trying')).value);
  await tab.secret('trying', String(tries));
}
/** Opens the windows as they were, or a terminal alone. */
async function back() {
  let was = {all: []}, top;
  const skip = which => { skipped.push(...was.all.filter(which)); was.all = was.all.filter(one => !which(one)); };
  try {
    was = JSON.parse((await tab.secret('desk')).value || '{"all": []}');
    was.all = was.all.filter(one => typeof one?.key === 'string' && Array.isArray(one.at) && one.at.length === 4);
    for (const {key, app, page, id} of was.all) if (id) { used.add(id); if (app) expected.set('app ' + app, id); else if (!/^(terminal|site) /.test(key)) expected.set(key, id); }
    // A page or a picture that stops the tab would do so at every start: where the last two did not end their first
    // seconds, only terminals and what was not saved come back.
    if (Number((await tab.secret('trying')).value) >= 2) skip(one => !one.text && !one.draft && !/^chat/.test(one.key));
    await trying().catch(error => note(error.message));
  } catch (error) { note(error.message); was = {all: []}; }
  closed_read = reads_closed(new Set(was.all.concat(skipped).map(one => one.id))).catch(error => note(error.message));
  was.all = was.all.filter(one => !one.key.startsWith('terminal ') || (Array.isArray(one.past) && Array.isArray(one.text) && one.text.every(Array.isArray)));
  if (PLAIN) skip(one => one.app);
  const main = was.all.find(({key}) => key === 'terminal 1'), {control, tunnel} = await cosmic('hello');
  if (main) { top = again(main); if (scene.title !== 'cosmic' && was.name !== NAME) windows.get('terminal 1').terminal.say('\n' + scene.motd, 'hello'); } else open('terminal');
  for (const one of was.all) if (one === main) top = windows.get('terminal 1'); else try { if (one.page && !one.page.url.startsWith('tab:')) { if (control || tunnel.wanted) later.push(one); } else top = again(one) ?? top; } catch (error) { note(error.message); }
  show_devices();
  // The tunnel may have come up meanwhile, and told so before there was a window that waits.
  if (later.length && (await cosmic('hello')).tunnel.up && await free()) reopen();
  top ??= windows.get('terminal 1');
  pen.fresh();
  await layouts(true); setTimeout(lifted, START_MS);
  if ((await tab.files()).some(file => file.path === LOOK)) await dressed().then(({problems}) => problems.forEach(one => note(`${LOOK}: ${one}`)), error => note(error.message));
  front(top); ((!top.terminal && top.chat?.text) || (top.terminal ?? windows.get('terminal 1').terminal).input).focus();
}

// --- the agents of the terminals ----------------------------------------------------------------
const agents = new Map(), asker = new Asker($('ask'));
asker.asks = () => states();
let agent_count = 0;
/** The person's own style, "" where there is none. */
const look = async () => decoder.decode(await kernel.bytes(LOOK) ?? new Uint8Array());
/** Lays the person's style over the desktop, where there is one. */
async function dressed(css) {
  return dress(css ?? await look(), [...windows.values()].filter(w => w.main || w.chat).map(w => w.node).concat($('all'), $('speak') ?? []));
}
const desk = {
  hosts, runs: doing, stop: stops, drawn: (path, text) => kernel.drawn(path, encoder.encode(text)),
  /** The look of the desktop, or with `css` another one, which is a file of the person's. */
  async style(css) {
    if (css === undefined) return {css: await look(), variables: variables(), base: base(), problems: []};
    const {taken, problems} = await dressed(css);
    if (!taken) { await dressed(); return {css: await look(), variables: variables(), problems, theirs: []}; }
    if (!await kernel.bytes(LOOK)) await kernel.write(LOOK, new Uint8Array());
    return {css, variables: variables(), problems, theirs: await kernel.drawn(LOOK, encoder.encode(css))};
  },
  windows: stack,
  /** What the query `sql` finds in what the desktop measured of itself, up to now. */
  async measure(sql) { await Measure.flush(); return cosmic('measure', {sql}); },
  size: () => ({width: $('desk').clientWidth, height: $('desk').clientHeight}), placed: w => stands_at(w), stacked: () => PHONE.matches, front, picture: w => pictured(stack(), w),
  open: name => { open(name); return windows.get(name); },
  browse: (url, agent) => browse(url, 'agent', {agent}),
  /** Shows the page `html`, which is kept as a file too: whoever changes the file sees the page change. */
  async draw(w, title, html, agent) {
    const names = new Set((await tab.files()).map(file => file.path)), leaf = title.toLowerCase().normalize('NFKD').replace(/\p{M}/gu, '').normalize('NFC').replace(/[^\p{L}\p{N}]+/gu, '-').replace(/^-|-$/g, '').slice(0, 40) || 'drawing';
    let file = w?.file;
    for (let i = 1; !file; i++) { const name = `${leaf}${i > 1 ? '-' + i : ''}.html`; if (!names.has(name) && ![...windows.values()].some(w => w.file === name)) file = name; }
    if (w && !w.node.isConnected) throw new Error('that window is closed');
    if (w) { w.draws(title, html); front(w); } else w = browse('', undefined, {agent, title, html});
    w.file = file; w.html = html;
    await kernel.drawn(file, encoder.encode(html)).then(theirs => { if (theirs.length) agent?.changed(theirs); }).catch(error => { w.file = undefined; note(`${file} was not kept: ${error.message}`); });
    return w;
  },
  shell(agent) {
    const theirs = [...windows.values()].filter(w => w.terminal && w.agent), mine = theirs.find(w => w.agent === agent);
    if (mine) return mine;
    // The terminal of one that has ended gives its place.
    const old = theirs.find(w => !agents.has(w.agent.id) && w.terminal.idle && !w.terminal.input.value), w = shellWindow(true, undefined, agent);
    if (old) { for (const side of ['left', 'top', 'width', 'height']) w.node.style[side] = old.node.style[side]; old.shut(); front(w); }
    return w;
  },
  events,
  /** A chat for another agent, which begins with `text`. */
  async talk(agent, title, text, model) {
    if (!(await cosmic('hello')).models.length) throw new Error('there is no key for a model yet');
    desk.sayable(text);
    const number = free_chat(2), w = chat(number, plainly(title ?? '').slice(0, 60).trim() || `Agent ${number}`, model ?? (agent.page ? undefined : agent.talk?.chat.next) ?? talk()?.next, agent);
    desk.say(agent, w, text);
    return w;
  },
  /** The person did something for it. */
  asked() { unasked = 0; },
  /** Fails where no agent takes `text` now: `w`, or a new one. Without a word of the person's, agents write to one another so often. */
  sayable(text, w) {
    if (w && !w.node.isConnected) throw new Error('that chat is closed');
    if (!text.trim() || text.length > SENT_MOST) throw new Error('a message has 1 to 65536 characters');
    if (unasked >= UNASKED_MOST) throw new Error(`agents wrote ${UNASKED_MOST} messages since the person last did: ask them how to go on`);
    if (!w?.chat.busy && talks().filter(one => one !== w && (one.chat.busy || one.due)).length >= AGENTS_MOST) throw new Error(`${AGENTS_MOST} agents work already: wait for one`);
    if (w?.chat.stopped) throw new Error('it is being stopped: write again in a moment');
    if (w?.chat.page.elsewhere()) throw new Error('its sessions are in use in a terminal: wait until that ends');
  },
  /** Gives the agent in `w` a message of `agent`'s, which says whose it is: `OTHERS` in cmd/cosmic/agent_auto.tl knows it by that. */
  say(agent, w, text) {
    // What the app in the window of the talk says is what was pressed and filled in there. The person's own version of it says that it is an app, as an agent may have written it.
    const here = agent.page?.chat === w.chat, mine = here && agent.own;
    // The limits are for agents.
    if (!mine) { desk.sayable(text, w); unasked++; } else if (w.chat.stopped) throw new Error('it is being stopped: press again in a moment');
    w.due = true;
    const talking = agent.page ? null : agent.talk?.w ?? [...windows.values()].find(one => one.terminal && one.terminal === agent.terminal), from = agent.from ?? (talking ? `the agent in window ${talking.id}, ${named(talking)}` : 'a line in a terminal');
    w.chat.say(mine ? text : `From ${from}:\n\n${text}`, !mine, !here, here).catch(error => note(error.message)).finally(() => { w.due = false; });
  },
  agents: agent => [...talks(), ...[...windows.values()].filter(w => !talked_in(w) && runs(w))].map(w => ({window: w.id, title: w.name ?? w.heading(), state: state_of(w), ...(w.chat?.said ? {text: w.chat.said.slice(0, 2000)} : {}), ...(agent.talk?.w === w ? {you: true} : {})})),
  files: async () => (await cosmic('files')).files.map(file => file.path),
  /** Whether `host` is of the person's own network. Nobody else is asked for its name. */
  own: async host => await kernel.route(host, true) === 'node',
  /** Whether auto mode may answer for the person. */
  auto: async () => (await tab.secret('auto')).value !== 'off',
  machines: () => cosmic('machines'), log: () => lines,
  /** The source of the app `name`: the person's, or the desktop's own. */
  async app(name) {
    const file = app_file(name), bytes = file && await kernel.bytes(file);
    if (bytes) return {file, text: decoder.decode(bytes), built_in: false};
    if (!Object.hasOwn(OWN, name)) throw new Error(`there is no app ${name}: of the desktop's own there is ${Object.keys(OWN).join(', ')}`);
    return {file, text: await own_text(file), built_in: true};
  },
  holds, calls: async () => (await cosmic('calls')).text, components: async () => (await cosmic('components', {})).index,
  state: async () => ({joined: (await cosmic('hello')).up, locked: tab.locked(), github: !!(await cosmic('secret', {name: 'github'})).value}),
  /** Gives what was said in the chat `id`, which is closed, to `out`, as its session holds it. */
  async said(id, out) {
    await closed.get(id)?.writing;
    const wrong = [], text = new TextDecoder(), status = await kernel.start(['agent', 'show', '--json'], {inside: true, env: {HOME: '/home/tab', XDG_DATA_HOME: sessions_of(id)}, out: (bytes, fd) => fd === 2 ? void wrong.push(decoder.decode(bytes)) : out(text.decode(bytes, {stream: true}))}).done;
    if (status) throw new Error(wrong.join('').trim() || 'its session could not be read');
  },
  settings, view: visit, meant: tab.meant, closed, contents, reopened, removes,
  began(agent) { working(); if (agent.terminal) for (const w of talks()) if (w.sessions === agent.sessions) w.chat.leave(); },
  /** Tells the person what an agent did. */
  did(agent, text, w) { note('agent: ' + text); agent.talk?.did(text, w); $('working').firstElementChild.textContent = 'Agent: ' + text; },
  ended(agent) {
    agents.delete(agent.id); working();
    if (agent.terminal) for (const {sessions, chat} of talks()) if (sessions === agent.sessions && (agent.chats || chat.later)) chat.follow(agent.goes_on);
    for (const w of windows.values()) if (w.terminal && w.agent === agent) w.terminal.shell.interrupt();
    cosmic('desktop', {agent: agent.id}).catch(() => {});
  },
};
/** The first chat, which has the sessions of the terminals, and the windows of all: the chats, then the terminals whose prompt had words. */
const talk = () => (windows.get('chat') ?? stack().find(w => w.chat && !w.terminal && !w.starter))?.chat, talked_in = w => !!w.chat && (!w.terminal || w.chat.began), talks = () => [...windows.values()].filter(talked_in).sort((a, b) => !!a.terminal - !!b.terminal);
const chat_key = number => number === 1 ? 'chat' : 'chat ' + number;
/** The lowest number that no open chat has. */
function free_chat(number = 1) { for (; ; number++) if (!windows.has(chat_key(number))) return number; }
/** Agents that work at a time, and the messages that they write to one another while the person says nothing. */
const AGENTS_MOST = 6, UNASKED_MOST = 40;
let unasked = 0;
const runs = w => !!w.terminal && [...agents.values()].some(agent => agent.terminal === w.terminal);
/** What the agent of `w` does. One that ran in a terminal is over, though words at its prompt may go on. */
const state_of = w => asker.waiting.some(({by}) => by && ((w.chat && by.talk?.w === w) || (w.terminal && by.terminal === w.terminal))) ? 'asks' : w.chat?.busy || runs(w) ? 'working' : !talked_in(w) || w.ran ? 'over' : w.chat.question ? 'asks' : 'idle';
/** What runs in `w`, each in words: an agent's turn, or the line of a terminal and its jobs. An app is no such thing, as it comes
 *  back with the desktop. `but` is a terminal whose own line does not count. */
function doing(w, but) {
  const {chat, terminal} = w, lines = terminal ? [...(line_of(w, but) ? [terminal.whole ?? terminal.ran_line ?? ''] : []), ...terminal.shell.jobs] : [];
  return [...(at_work(chat) ? ['an agent at work'] : []), ...lines.map(line => { const said = plainly(bare(line)).trim() || 'a command'; return said.length > 100 ? said.slice(0, 100) + '…' : said; })];
}
const at_work = chat => !!(chat?.works?.() ?? chat?.busy), line_of = ({terminal}, but) => terminal !== but && !!terminal?.began && !terminal.idle;
/** A line that ends sooner than this, in milliseconds, has no Stop, as the title line would only flicker. */
const LONG_MS = 1000;
/** Shows in the title line of `w` whether its agent asks, and Stop while something runs there. */
function run_shown(w) {
  if (w.terminal && !w.terminal.shell) return;
  const line = line_of(w) || !!w.terminal?.shell?.jobs.length, all = doing(w), now = at_work(w.chat) || (line && !!w.long);
  if (!line) { clearTimeout(w.lasts); w.lasts = undefined; w.long = false; } else w.lasts ??= setTimeout(() => { w.long = true; run_shown(w); }, LONG_MS);
  const [state, stop] = w.node.querySelectorAll('header > .state, header > .stop');
  state.hidden = state_of(w) !== 'asks'; stop.hidden = !now; stop.title = now ? `Ends ${all.join(', ')}` : ''; w.node.classList.toggle('busy', now);
}
/** Ends that, as Ctrl-C or Stop does. */
function stops(w, but) {
  if (at_work(w.chat)) w.chat.stop();
  if (line_of(w, but)) w.terminal.breaks_off();
  if (w.terminal?.shell.jobs.length) w.terminal.shell.ends?.();
}
/** Tells of each agent whose state is another, and shows it. */
function states() {
  for (const w of windows.values()) if (talked_in(w) || runs(w) || (w.terminal && w.state)) {
    const state = state_of(w), was = w.state;
    w.state = state === 'over' ? null : state; w.ran = runs(w);
    if (state !== was && (was || state !== 'idle')) events.tell('agent', {window: w.id, title: w.name ?? w.heading(), state, ...(state === 'idle' && w.chat.said ? {text: w.chat.said.slice(0, 2000)} : {})});
  }
  for (const w of windows.values()) run_shown(w);
}
function working() {
  states(); shows();
  const busy = [...agents.values()].filter(agent => !agent.quiet && (!agent.talk || agent.talk.chat.busy));
  // The talk in front shows that itself, with a Stop of its own.
  $('working').hidden = !busy.length; $('working').classList.toggle('talks', busy.every(agent => agent.talk));
  $('working').firstElementChild.textContent = 'Agent at work';
}
$('stop').onclick = () => { for (const agent of [...agents.values()]) if (agent.talk) agent.talk.chat.stop(); else agent.stop(); };

// --- windows ----------------------------------------------------------------------------------
const windows = new Map();
/** The windows, each with the app that draws the talk in it, where it is a chat. */
const running = () => [...windows.values()].flatMap(w => w.shown ? [w, w.shown] : [w]);
/** The windows, the one on top first: of two at one height, the later one, as the browser draws it. */
function stack() { return [...windows.values()].reverse().sort((a, b) => b.node.style.zIndex - a.node.style.zIndex); }
let height = 1, placed = 0;
/** An id for a window, as `k7f2`: chance alone, as a count would begin anew on each copy of the desktop, with no letter that looks like another or
 *  makes a word. None that a window has or had. */
function fresh_id() {
  const letters = 'bcdfghjkmnpqrstvwxz', all = letters + '23456789';
  for (;;) { const id = [...crypto.getRandomValues(new Uint32Array(4))].map((one, i) => (i ? all : letters)[one % (i ? all : letters).length]).join(''); if (!used.has(id)) { used.add(id); return id; } }
}
/** The setting of the desktop itself, a line of the person's file of defaults: `desktop: layout columns`. */
const LAYOUT = {name: 'layout', value: 'free', choices: ['free', 'columns']};
let layout = LAYOUT.value, laying;
/** Reads that setting; at the `start`, windows that came back bring their columns. */
async function layouts(start = false) {
  const got = (await begins(['desktop'], [LAYOUT]).catch(error => { note(error.message); return []; }))[0]?.value ?? LAYOUT.value;
  if (got === layout) return;
  layout = got; $('desk').classList.toggle('columns', got === 'columns');
  for (const w of windows.values()) if (!start || !w.at) stands_at(w); else lays();
}
/** Keeps where `w` stands, or where the person let go of it, as parts of the desktop, for the next layout. Its style says so also where it has the whole screen. */
function stands_at(w, x, y) {
  const {width, height} = desk.size(), [left, top, wide, tall] = ['left', 'top', 'width', 'height'].map(side => parseFloat(w.node.style[side]) || 0);
  w.at = {across: (x ?? left + wide / 2) / width, down: (y ?? top + tall / 2) / height}; lays();
}
/** Has the windows stand where the layout puts them (cmd/cosmic/tabos/layout.tl), once what goes on now is done, and no pointer is down: what it presses or drags stays below it. */
function lays() {
  if (layout !== 'columns' || PHONE.matches) return;
  clearTimeout(laying); laying = setTimeout(async () => {
    if (pressed) { waits = true; return; }
    const mine = laying, {width, height} = desk.size(), all = stack();
    const {places} = await cosmic('layout', {width, height, spots: all.map(({id, at}) => ({id, ...at}))}).catch(error => { note(error.message); return {places: []}; });
    if (mine !== laying) return;
    if (pressed) { waits = true; return; }
    for (const {id, x, y, width: wide, height: tall, moved} of places) {
      const w = all.find(w => w.id === id);
      Object.assign(w.node.style, {left: x + 'px', top: y + 'px', width: wide + 'px', height: tall + 'px'});
      // It stays of the column that it was put in, also while there is room for fewer.
      w.at = {across: moved || !w.at ? (x + wide / 2) / width : w.at.across, down: (y + tall / 2) / height};
    }
  });
}
/** At the start the windows that were there come one after another, each with its column, so the first layout waits for them. */
let pressed = true, waits = false;
const START_MS = 2000, lifted = () => { pressed = false; if (waits) { waits = false; lays(); } };
addEventListener('pointerdown', () => { pressed = true; }, true); addEventListener('pointerup', lifted, true); addEventListener('pointercancel', lifted, true);
// A mouse that is let go over a page in a frame tells only that page.
addEventListener('pointermove', event => { if (pressed && !event.buttons) lifted(); }, true);
addEventListener('resize', () => lays());
/** The ids that windows have or had, and those of the windows that were open last: of an app by `app FILE`, of others by their key. Sites and terminals
 *  are counted anew, so they bring theirs. */
const used = new Set(), expected = new Map();
/** The windows that nobody has opened yet, whose programs run already, and how long after all of cosmic has loaded they start. */
const ahead = new Map(), AHEAD_MS = 2000;
function el(name, text, more = {}) { const node = document.createElement(name); if (text != null) node.textContent = text; return Object.assign(node, more); }
function front(w) {
  const was = w.node.classList.contains('front') && stack()[0] === w;
  w.node.style.zIndex = ++height;
  for (const {node} of windows.values()) node.classList.toggle('front', node === w.node);
  w.node.dispatchEvent(new Event('turn', {bubbles: true})); if (!was) lays();
  // On a phone the others are out of sight, so what is typed goes to this one, or nowhere.
  if (!PHONE.matches || w.node.contains(document.activeElement)) return;
  // Who writes in a sheet or a question goes on there.
  if (document.activeElement?.closest('[popover]')) return;
  if (w.terminal && document.body.classList.contains('typing')) return w.terminal.input.focus();
  if (document.activeElement?.closest('.window')) document.activeElement.blur();
}
/** A terminal that makes room is no narrower than this, in pixels: about 60 letters. */
const TERMINAL_LEAST = 540;
/** The windows that are shown anew where they are, by their keys. */
const still = new Set();
/** The window `key`, which nobody sees yet. */
function framed(key) {
  const node = $('window').content.firstElementChild.cloneNode(true), head = node.firstElementChild;
  let says = '';
  const w = {key, node, body: node.lastElementChild, kind: () => key.split(' ')[0].replace(/^edit$/, 'editor'), heading: () => says,
    says: async () => ({text: said(w.body)}), shut: () => head.lastElementChild.click(), title: text => { says = text; head.firstElementChild.textContent = w.label ? `${text} (${w.label})` : text; },
    // What someone called it, by /dev/windows/ID/ctl. No question to the person names it so.
    labels: label => { w.label = label; w.title(says); }};
  return w;
}
/** The window `key`, made where there is none, `right` at the right edge. */
function show(key, title, wide, tall, right = false, id = expected.get(key)) {
  let w = windows.get(key);
  if (!w) {
    w = ahead.get(key) ?? framed(key); ahead.delete(key); w.id = id ?? fresh_id(); expected.delete(key);
    const {node} = w, head = node.firstElementChild;
    const desk = $('desk').getBoundingClientRect(), beside = windows.get('guide')?.node.offsetLeft ?? 0, step = placed++ % 7;
    // A new window leaves the guide to be read, where there is room beside it.
    const room = {width: beside > wide + 30 ? beside : desk.width, height: desk.height};
    node.style.width = Math.min(wide, room.width - 20) + 'px'; node.style.height = Math.min(tall, room.height - 20) + 'px';
    node.style.left = Math.max(8, Math.min(20 + (step % 2) * (room.width - wide - 40) + step * 14, room.width - wide - 10)) + 'px'; node.style.top = Math.max(8, Math.min(16 + step * (step % 2 ? 90 : 38), room.height - tall - 10)) + 'px';
    if (key === 'terminal 1' && desk.width > wide + 60) { node.style.left = Math.round((desk.width - wide) / 2) + 'px'; node.style.top = Math.round(Math.max(16, (desk.height - tall) * 0.4)) + 'px'; }
    if (right) { node.style.left = Math.max(8, room.width - wide - 20) + 'px'; node.style.top = '16px'; placed--; }
    node.addEventListener('pointerdown', () => { if (!PHONE.matches) front(w); });
    head.onclick = event => {
      if (event.target.closest('button, select')) return;
      if (!PHONE.matches) w.terminal?.input.focus({preventScroll: true});
    };
    head.lastElementChild.onclick = event => { if (w.unsaved && !w.sure && (w.unkept?.() === undefined || too_long(w))) { w.sure = true; return w.title(title + ' is not saved. Close it again to drop the change.'); } seeks.gone(w); puts_by(w); w.gone?.(); asker.forget(node); node.remove(); windows.delete(key); if (OWN[key]) ready_soon(300); events.tell('closed', {window: w.id, title: w.name ?? w.heading()}); const next = stack()[0]; if (next) { front(next); if ((event.isTrusted || shutting) && !PHONE.matches && !next.agent) next.terminal?.input.focus({preventScroll: true}); } };
    node.querySelector('.seek').onclick = () => seeks.open(w);
    node.querySelector('header > .stop').onclick = () => stops(w); node.addEventListener('turn', () => run_shown(w));
    node.querySelector('.tag').onclick = () => types_tags(w);
    // Once the first prompt is there, and whoever opens it has said what it is.
    w.tag = ''; setTimeout(() => { if (w.tagging === undefined) tagged(w).catch(error => note(error.message)); }, 100);
    head.ondblclick = event => { if (!event.target.closest('button, select') && !PHONE.matches) node.classList.toggle('wide'); };
    head.onpointerdown = event => {
      if (event.target.closest('button, select') || node.classList.contains('wide') || PHONE.matches) return;
      const x = event.clientX - node.offsetLeft, y = event.clientY - node.offsetTop, at = {left: node.offsetLeft, top: node.offsetTop};
      head.setPointerCapture(event.pointerId);
      head.onpointermove = e => { node.style.left = e.clientX - x + 'px'; node.style.top = Math.max(0, e.clientY - y) + 'px'; };
      head.onpointercancel = () => { head.onpointermove = null; lays(); };
      head.onpointerup = e => {
        const moved = e.clientX - x !== at.left || e.clientY - y !== at.top; head.onpointermove = null;
        if (moved && layout === 'columns') { const desk = $('desk').getBoundingClientRect(); stands_at(w, e.clientX - desk.left, e.clientY - desk.top); }
      };
    };
    windows.set(key, w); $('desk').append(node); events.tell('opened', {window: w.id, title});
  }
  w.title(title); if (!still.delete(key)) front(w);
  return w;
}
const seeks = finding(() => stack().find(w => w.node.classList.contains('front')), text => search(text));
/** Marks `w` as opened by `agent`, where there is one. */
function marked(w, agent) { w.agent = agent ?? null; w.node.classList.toggle('agents', !!agent); return w; }
/** Marks `w` as `agent`'s, unless the person had it open. */
const shown = (w, agent) => 'agent' in w ? w : marked(w, agent);
let shutting = false;
/** Closes the window in front, but for the terminal that is always there. */
function shut() { if (document.querySelector('dialog:modal')) return; shutting = true; try { (stack().find(w => w.node.classList.contains('front')) ?? stack()[0])?.node.querySelector('.close')?.click(); } finally { shutting = false; } }
// A tab of a browser never gets this key. The page in a window of its own does, and in full screen where it may ask.
addEventListener('keydown', event => {
  if (event.key?.toLowerCase() !== 'w' || event.altKey || !(event.metaKey || (event.ctrlKey && !event.target.closest?.('.term')))) return;
  event.preventDefault(); if (!event.repeat) shut();
});
// An app that is in front has the keys that no field takes.
addEventListener('keydown', event => { if (!event.defaultPrevented && (event.target === document.body || event.target.closest?.('.window.front')) && [...windows.values()].find(w => w.node.classList.contains('front'))?.takes_key?.(event)) event.preventDefault(); });
document.addEventListener('fullscreenchange', () => { if (document.fullscreenElement) navigator.keyboard?.lock?.(['KeyW']).catch(() => {}); });
// So the browser asks before the tab goes, where that would end or lose something.
addEventListener('beforeunload', event => {
  if (!leaving && (reporting?.() || document.querySelector('#remark:not([hidden]) textarea')?.value.trim() || [...kernel.live].some(program => !program.shell && !program.agent?.quiet && (!program.agent?.talk || program.agent.talk.chat.busy)) || [...windows.values()].some(w => w.unsaved || (w.terminal ? !w.main : w.key.startsWith('site '))))) event.preventDefault();
});
const apps = {machines: () => own('machines'), files: () => own('files'), search: () => search(), log: () => own('log'), guide, pen: () => pen.starts(), chat: last_chat, agent: () => { another_chat(talk()?.next); }, home: () => guide('Take it home'), terminal: () => shellWindow(), another: () => shellWindow(true)};
function open(name) { apps[name]()?.catch?.(error => note(error.message)); }
/** The windows of the desktop's own that are apps (apps/ beside this file), each with its title and size. The person's file of the same name,
 *  apps/NAME.tl, takes its place. */
const OWN = {files: ['Files', 420, 300], search: ['Search', 480, 520], machines: ['Machines', 460, 340], log: ['Log', 560, 260], view: ['View', 640, 520], edit: ['Editor', 480, 560], chat: ['Chat', 380, 560]}, FIRST = ['files', 'search'], own_name = file => { const [, name] = /^apps\/(\w+)\.tl$/.exec(file) ?? []; return Object.hasOwn(OWN, name) ? name : null; };
const own_text = file => fetch(new URL(file, import.meta.url)).then(got => { if (!got.ok) throw new Error(`${file} did not load: ${got.status}`); return got.text(); });
/** The search over all windows and files, for `text` where there is one: it is typed there. */
async function search(text) {
  const w = own('search');
  // What is typed before it is there goes nowhere, and where the person went on, the keys stay.
  document.activeElement?.blur();
  await w.check();
  const field = w.body.querySelector('.ui-field input');
  if (text && field) { field.value = text; field.dispatchEvent(new Event('input')); }
  if ((!PHONE.matches || !text) && w.node.classList.contains('front') && document.activeElement === document.body) field?.focus();
}
/** Has the window of machines show how the tailnet stands now. */
function looks() { kernel.meets().catch(error => note(error.message)); windows.get('machines')?.ticks?.(); }
function own(name) {
  const there = windows.get(name), [title, wide, tall] = OWN[name];
  if (there) { front(there); there.ticks?.(); return there; }
  const w = show(name, title, wide, tall);
  if (w.rest) { if (w.problems.length) w.draws(); return w; }
  return teal(Object.assign(w, {file: `apps/${name}.tl`, name: title}));
}
/** Runs those of the desktop's own apps that are opened most before they are opened, once nothing else is to do, so that each shows at once. The person's file in the place of
 *  one waits until they open it, as it may do anything. */
async function readies() {
  if (FIRST.every(name => windows.has(name) || ahead.has(name))) return;
  const there = await names();
  if (!loaded || PHONE.matches || PLAIN || tries > 2 || changing || document.hidden) return;
  for (const name of FIRST) if (!windows.has(name) && !ahead.has(name) && !there.has(`apps/${name}.tl`)) ahead.set(name, teal(Object.assign(framed(name), {file: `apps/${name}.tl`, name: OWN[name][0]})));
}
let readying, loaded = false;
const ready_soon = (ms = AHEAD_MS) => { clearTimeout(readying); readying = setTimeout(() => readies().catch(error => note(error.message)), ms); };
/** Ends those that nobody has opened. */
const unready = () => { for (const w of ahead.values()) w.gone(); ahead.clear(); };
/** The file of the settings of a window, which an editor shows as it does any other. */
const DEVICE = /^\/dev\/windows\/(\w+)\/settings$/;
/** The settings of the window `w` as a text, or, with a `text`, sets those that it names, and gives what it set. Each kind of window says
 *  what it has by `w.settings()`: rows of cosmic/settings.tl with `change(value)`. */
async function settings(w, text) {
  const all = [...await w.settings?.() ?? [], {...TAG, value: w.tag, change: value => tags(w, value)}], list = all.map(({change, ...one}) => one), got = await cosmic('settings', {list, text});
  if (text === undefined) return got.text;
  for (const {name, value} of got.changes) await all.find(one => one.name === name).change(value);
  reread(w);
  return got.changes;
}
/** Has the editor that shows the settings of `w` read them again. */
function reread(w) { const path = `/dev/windows/${w.id}/settings`; windows.get('edit ' + path)?.follows?.(path); }
/** The settings that a new window called `names` begins with, of those in `list`: what the person's file of defaults gives it, and then what was
 *  `chosen` for it before. */
async function begins(names, list, chosen = {}) {
  const {changes, wrong} = await cosmic('settings', {list: [...list, TAG], names, chosen});
  for (const why of wrong) note(`${DEFAULTS}, for ${names.at(-1)}: ${why}`);
  return changes.filter(({name}) => name !== TAG.name);
}
/** What the person's file of defaults may call the window `w`. */
const names_of = w => w.path !== undefined ? [w.kind(), w.path, w.path.replace(/^.*\//, '')] : w.file ? ['app', w.file.slice('apps/'.length, -'.tl'.length)] : [w.kind()];
/** The setting that each window has: the commands in the row under its title. */
const TAG = {name: 'tag', value: ''};
/** Reads that of `w` again, and shows the row, each command as a button that enters just what it shows. */
async function tagged(w) {
  const mine = w.tagging = (w.tagging ?? 0) + 1, {changes} = await cosmic('settings', {list: [TAG], names: names_of(w), chosen: w.chosen ?? {}}), tag = changes[0]?.value ?? '';
  const {commands} = tag ? await cosmic('row', {tag, file: w.path?.replace(/^.*\//, '')}) : {commands: []};
  if (mine !== w.tagging) return;
  w.tag = tag;
  const row = w.node.querySelector('.tags') ?? el('div', null, {className: 'tags'});
  // What the person types there stays, and so does a row that is the same.
  if (row.querySelector('input') || (commands.length && commands.join('\n') === [...row.children].map(one => one.textContent).join('\n'))) return;
  // A program may set it: a press that meant what stood there before does nothing.
  const since = performance.now();
  row.replaceChildren(...commands.map(line => el('button', line, {onclick: () => { if (performance.now() - since > 500) does_command(w, line).catch(error => note(error.message)); }})));
  if (commands.length) w.body.before(row); else row.remove();
}
/** Has `value` be the commands of `w` alone. */
function tags(w, value) { w.chosen = {...w.chosen, tag: value}; return tagged(w).then(() => reread(w)); }
/** Runs `line`, a command of the row of `w`, or opens the file of its settings. It reads what stands in the editor, so that is saved first. */
async function does_command(w, line) {
  if (line === 'Settings') return void await edit(`/dev/windows/${w.id}/settings`, undefined, true);
  if (w.unsaved && w.saves) await w.saves();
  await runs_line(line, folder_of({w}), w);
}
/** Has the person type the commands of `w` in the place of the row. Enter keeps them, and Escape leaves them as they were. */
function types_tags(w) {
  const over = () => { row.replaceChildren(); return tagged(w); };
  if (w.node.querySelector('.tags input')) return w.node.querySelector('.tags input').focus();
  const row = w.node.querySelector('.tags') ?? el('div', null, {className: 'tags'}), field = el('input', null, {value: w.tag, spellcheck: false, autocapitalize: 'off', autocomplete: 'off', placeholder: w.path === undefined ? 'ls; Settings' : 'wc -w $file; Settings', ariaLabel: 'Commands of this window, with ; between them'});
  field.onkeydown = async event => {
    if (event.key === 'Escape') { event.stopPropagation(); return void over(); }
    if (event.key !== 'Enter' || event.isComposing) return;
    try { const {changes} = await cosmic('settings', {list: [{...TAG, value: w.tag}], text: `tag ${field.value}`}); if (changes.length) w.chosen = {...w.chosen, tag: changes[0].value}; await over(); reread(w); } catch (error) { w.title(error.message); }
  };
  row.replaceChildren(field); w.body.before(row); field.focus();
}
const DEFAULTS = '.config/cosmic/settings';
/** Brings the file `path` to the front: the editor where it is a plain text that is edited already, or else what shows it. */
async function visit(path, agent, at) {
  if (DEVICE.test(path)) return shown(await edit(path), agent);
  // Where the person types, an agent moves nothing. What is no text has no lines.
  if (at?.line && !(await tab.read(path)).subarray(0, 4096).includes(0)) {
    const typed_in = agent && windows.get('edit ' + path);
    if (typed_in && typed_in.node.contains(document.activeElement)) { front(typed_in); return typed_in; }
    return shown(await edit(path, undefined, false, at), agent);
  }
  const edited = !/\.(md|svg|html?)$/i.test(path) && !is_app(path) && !windows.has('view ' + path) ? windows.get('edit ' + path) : null;
  if (!edited) return view(path, agent);
  front(edited); return edited;
}
/** Shows the file `path` in a window, by the app `view`. What is no text and no picture, and a page of HTML, whose scripts run, goes in a frame of its own. */
async function view(path, agent) {
  if (is_app(path)) return opened(path);
  const {blob, type} = await cosmic('read', {path}), head = new Uint8Array(await blob.slice(0, 4096).arrayBuffer()), picture = !!raster(head) || /^image\/svg/.test(type);
  if (!picture && (/html/.test(type) || (!/^text|json|javascript|xml/.test(type) && head.includes(0)))) return browse('tab:/' + encodeURIComponent(path), undefined, {agent});
  const key = 'view ' + path, is_new = !windows.has(key), w = shown(show(key, path, 640, 520), agent);
  if (!is_new) return w;
  w.kind = () => picture ? 'picture' : 'text';
  teal(Object.assign(w, {file: 'apps/view.tl', path, name: path}));
  if (!picture) w.says = async () => ({text: decoder.decode(await tab.read(path))});
  return w;
}
/** Opens a link of a file: a site of the tailnet in a window, and any other in a tab of the browser. */
async function browseOut(to) { if (await known(new URL(to).hostname).catch(() => false)) browse(to, 'agent'); else open_out(to); }
const TEXTS_MOST = 8 << 20, NOTHING_TO_FIND = {finds: () => ({look() {}, go() {}, drop() {}})};
/** Opens `path` in the app `edit`. `typing`: the person asked for it, and types in it next. `at`: the line and column to show. */
async function edit(path, draft, typing = false, at = null) {
  const [, device] = DEVICE.exec(path) ?? [], whose = () => { const w = [...windows.values()].find(w => w.id === device); if (!w) throw new Error('that window is closed'); return w; };
  if (device) whose();
  // They stand beside the terminal, where what a program says is read, and each a little lower than the last.
  const others = [...windows.keys()].filter(key => key.startsWith('edit ')).length, is_new = !windows.has('edit ' + path), w = show('edit ' + path, path, 480, 560, true);
  const area = () => w.body.querySelector('.ui-editor textarea');
  if (is_new) {
    if (!PHONE.matches) { w.node.style.top = 16 + others % 5 * 44 + 'px'; if (!windows.has('guide')) aside(w); }
    teal(Object.assign(w, {file: 'apps/edit.tl', path, name: path, draft, unsaved: draft !== undefined}));
    const says = w.says;
    w.says = async () => area() ? {text: area().value} : says();
    w.finds = done => (area()?.parentNode ?? NOTHING_TO_FIND).finds(done);
    const field = () => area() ?? (() => { throw new Error(`the editor of ${path} does not run`); })();
    // Whoever saves it: what an agent put here leaves the old text in .old/, and is the person's once they typed in it. Where nothing
    // changed, an agent's text does not become the person's.
    let wrote = null, typed = false, failed = '', writes = 0;
    // Who wrote the last texts that the app was told, as one may be kept while the next is typed.
    const sent = [], plain = text => text.replaceAll('\r\n', '\n');
    w.sends = text => { const last = sent.at(-1); if (last?.text !== text) { sent.push({text, by: wrote, theirs: typed}); while (sent.length > 1 && sent.reduce((all, one) => all + one.text.length + 1000, 0) > TEXTS_MOST) sent.shift(); } else Object.assign(last, {by: wrote, theirs: typed}); };
    w.body.addEventListener('input', () => { typed = true; });
    w.keeps = async text => {
      // What it was never told is the app's own.
      if (device) { try { await settings(whose(), text); } catch (error) { failed = error.message; throw error; } failed = ''; return; }
      const bytes = encoder.encode(text), of = sent.findLast(one => one.text === plain(text)), count = writes, {by, theirs} = of ?? {by: null, theirs: false};
      try {
        if (await tab.read(path).then(was => decoder.decode(was), () => null) !== text) {
          if (by || !of) { const theirs = await kernel.drawn(path, bytes); if (theirs.length) by?.changed(theirs); }
          if (of && (!by || theirs)) await tab.write(path, bytes);
        }
      } catch (error) { failed = error.message; throw error; }
      if (count === writes) { wrote = null; if (area()?.value === of?.text) typed = false; }
      goes_on(path).catch(() => {});
    };
    w.saves = async () => {
      failed = ''; field().dispatchEvent(new KeyboardEvent('keydown', {key: 's', ctrlKey: true, cancelable: true})); await w.settles();
      if (failed || w.unsaved) throw new Error(failed || `${path} is not saved`);
    };
    // As if it were typed, where the field can take the focus, so that Undo brings back what was there.
    w.writes = (value, more, by) => {
      const text = field(); if (value.length + (more ? text.value.length : 0) > text.maxLength) throw new Error('the text is too large for an editor');
      const was = more && typed, had = document.activeElement, from = more ? text.value.length : 0;
      text.focus({preventScroll: true}); text.setSelectionRange(from, text.value.length);
      if (document.activeElement !== text || !document.execCommand(value ? 'insertText' : 'delete', false, value)) { text.setRangeText(value, from, text.value.length, 'end'); text.dispatchEvent(new Event('input', {bubbles: true})); }
      writes++; wrote = by ?? (more ? wrote : null); typed = !by || was;
      if (had !== text) { text.blur(); had?.focus({preventScroll: true}); }
    };
    // Brings a line in sight, which is then selected, or the place before a column of it, which cosmic counts in bytes.
    w.goes = at => {
      const text = area(); if (!at?.line || !text) return;
      const all = text.value.split('\n'), line = Math.min(at.line, all.length) - 1, from = all.slice(0, line).join('\n').length + (line > 0), {length} = all[line], column = decoder.decode(encoder.encode(all[line]).subarray(0, (at.column || 1) - 1)).length;
      text.setSelectionRange(from + column, from + (at.column ? column : length)); text.parentNode.dispatchEvent(new Event('fit'));
    };
  }
  const had = document.activeElement;
  await w.check(); w.goes(at);
  if (typing && !PHONE.matches && (document.activeElement === had || document.activeElement === document.body)) area()?.focus();
  return w;
}
let terminals = 0;
/** The person's terminal in front, or a new one where there is none, or where `another` is asked for: `agent`'s own, with one. */
function shellWindow(another = false, was, agent = null) {
  const last = stack().find(w => w.terminal && !w.agent);
  if (last && !another) { front(last); last.terminal.input.focus(); return last; }
  const w = show('terminal ' + ++terminals, terminals === 1 ? 'Terminal' : `Terminal ${terminals}`, 760, 480, false, was?.id);
  const terminal = w.terminal = new Terminal(w.body); terminal.window = w.id;
  const shell = new Shell(terminal, kernel, agent ? lent(agent) : tab, agent);
  marked(w, agent); w.says = async () => ({text: terminal.text()});
  terminal.shell = shell;
  const name = w.name = terminals === 1 ? 'Terminal' : `Terminal ${terminals}`;
  terminal.ended = (line, status) => events.tell('ended', {window: w.id, line: bare(line), status: Number(status) || 0});
  terminal.named = running => w.title(running ? `${name}: ${running}` : name);
  if (agent) terminal.print('This terminal is the agent\'s. The agent reads all that is here, and what runs here may do no more than the agent.\n\n', 'hello'); else terminal.ran = ran;
  if (w.key === 'terminal 1') {
    // The one that is always there: its shell may end, and another begins in it.
    w.node.querySelector('.close').remove(); w.main = true; w.node.classList.add('first');
    // From the first prompt on, what the page measures is kept.
    terminal.readies.push(() => {
      try { Measure.begin(batch => cosmic('measured', batch), {phone: PHONE.matches, first: !seen_before, locked: tab.locked()}, () => ({programs: kernel.live.size, windows: windows.size})); } catch (error) { note(error.message); }
    });
  }
  if (was) { terminal.back(was); if (was.ran) terminal.print('What ran here has ended.\n', 'hint'); } else if (w.main) terminal.print(scene.motd, 'hello');
  w.gone = () => { if (w.chat) { asker.over(); w.chat.shut(); } shell.stop(); };
  if (!agent) worded(w);
  shell.start(status => { if (w.main) { if (status === 0) terminal.clear(); terminal.print(scene.motd, 'hello'); } else { shell.stop(); w.node.querySelector('.close')?.click(); } });
  // What the person types goes on where it went.
  if (!agent) terminal.input.focus();
  return w;
}
/** Gives the terminal of `w` a talk with the agent, for the lines that are words. */
function worded(w) {
  const {terminal} = w;
  w.chat = new Talk(terminal, talked(w, {}));
  w.seen.at_prompt = true;
  terminal.prompted = () => cosmic('hello').then(async ({models}) => {
    w.chat.on = models.length > 0; terminal.aim();
    // The command may have brought a key, or taken one.
    if (offered && offered.keys !== models.join()) for (const w of windows.values()) w.lists?.();
    // Once for a visitor: what the prompt takes, now that there is a key.
    if (!w.chat.on || (await tab.secret('prompt.keyed')).value) return;
    await tab.secret('prompt.keyed', 'yes');
    terminal.say(`\nYou can use plain words here now. $ is the shell, and ✦ is the agent. ${PHONE.matches ? 'A tap on that sign' : 'Shift-Enter'} sends a line to the other one. With your words goes what this terminal showed since the last ones, but for keys.\n\n`, 'hint');
  }).catch(error => note(error.message));
}
// --- the story, which cosmic tells (cmd/cosmic/tabos/story.tl), and the sky ------------------------------
/** What the page showed first, and whether its visitor goes on without a passkey. */
let scene, open_said = false;
/** Asks for the next words: `about` a line that ran, a `hint`, or a `rest` of the hands. The stars that this lit shine. */
async function story(about, more) {
  const {models} = await cosmic('hello'), got = await cosmic('story', {about, model: models.length > 0, up, locked: tab.locked() || !self.PublicKeyCredential, offered: !!offer || (IOS && !alone()), ...more});
  if (got.lit) heaven.light(got.lit, true);
  // The shell has its files from the page.
  if (got.wrote?.length) await kernel.told(got.wrote);
  return got;
}
/** Tells the story that the person saved `path`: their words go to the terminal. */
async function goes_on(path) {
  const w = stack().find(w => w.terminal?.idle && !w.agent);
  if (path !== 'stars.csv' || !w) return;
  const {touched} = hands, {say, named} = await story('saved'); if (!say) return;
  w.terminal.say(say, 'hint');
  // On a phone the terminal may be out of sight, and the way on with it.
  if (PHONE.matches && named && hands.touched === touched) front(w);
}
const word = async (name, on) => (await cosmic('story', {about: 'word', name, on})).is;
/** Says what follows from a line that a terminal ran. Where that changed the sky, the windows go for a moment first. */
async function ran(line, status, terminal) {
  const {touched} = hands, {say, shows, star, lasts} = await story('line', {line, status});
  if (shows) {
    await painted().catch(() => {});
    // Not from someone who goes on typing, or who is asked something.
    if (hands.touched === touched && !terminal.input.value && !asker.waiting.length && !waiting) {
      // The keyboard of a phone lies over half of the sky.
      if (PHONE.matches) document.activeElement?.blur();
      await heaven.gaze(star, lasts);
    }
  }
  if (say) terminal.say(say, 'hint');
}
/** The hands: when they last did something, when a message last came, and how many did. */
const hands = {touched: Date.now(), said: Date.now(), count: 0,
  /** Whether it is time for a message: they have rested for 20 s, the first comes after half a minute, and each waits longer than the last. */
  rest(now = Date.now()) { return now - this.touched > 20_000 && now - this.said > (this.count ? Math.min(this.count + 1, 8) : 0.5) * 60_000; }};
for (const what of ['keydown', 'pointerdown']) addEventListener(what, () => { hands.touched = Date.now(); }, true);
/** Says the next message in every terminal where nothing runs and nothing is typed, if the one in front is such a one. */
async function wall() {
  const free = w => w.terminal?.idle && !w.terminal.input.value && !w.terminal.queue.length && !w.terminal.talk?.works() && !w.terminal.talk?.spoke();
  const all = stack().filter(w => w.terminal && !w.agent);
  if (document.hidden || waiting || !all.length || !free(all[0]) || !hands.rest()) return;
  hands.said = Date.now(); hands.count++;
  const {say} = await story('rest', {time: new Date().toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'})});
  if (say) for (const w of all) if (free(w)) w.terminal.say(say, 'hint');
}
const heaven = sky($('sky'), $('loading'));
let painting = Promise.resolve(), drawn = 0;
// A page that a picture stopped does not get to say that it was left.
addEventListener('pagehide', () => { localStorage['sky.left'] = 'yes'; });
/** Shows the file sky.svg behind the windows, as an image, in which nothing runs; without one, there are the page's own few stars.
 *  A small one can take for ever to draw, and would stop the page at each start: one that did so twice waits until it is another. */
function painted() {
  return painting = painting.catch(() => {}).then(async () => {
    const file = (await cosmic('files')).files.find(({path}) => path === 'sky.svg'), at = file?.at ?? 0;
    if (at === drawn) return;
    const fresh = drawn !== 0 || performance.now() > 10_000; drawn = at;
    if (!file || file.size > 4 << 20) return heaven.paint(null);
    const [last, times] = (await tab.secret('painting')).value.split(' ').map(Number), before = last === at && !localStorage['sky.left'] ? times : 0;
    localStorage.removeItem('sky.left');
    if (before > 1) return shellWindow().terminal.say('\nsky.svg stopped this page, so it is not shown. Draw it again, or: rm sky.svg\n\n', 'hint');
    await tab.secret('painting', `${at} ${before + 1}`);
    await heaven.paint(`data:image/svg+xml;base64,${to64(await kernel.bytes('sky.svg'))}`, fresh);
    // It is on the screen once the page has drawn two frames, and still answers.
    await new Promise(done => { const late = setTimeout(done, 3000); requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(late); setTimeout(done, 500); })); });
    await tab.secret('painting', '');
  });
}
/** Types `line`, which speaks of the files as this page names them: in a terminal that has gone elsewhere, for the home directory. */
const run_here = line => type(line, true);
/** Puts `line` at the prompt of a terminal where nothing runs and nothing is typed, and enters nothing. */
function puts(line) {
  const w = stack().find(w => w.terminal?.idle && !w.agent && !w.terminal.input.value) ?? shellWindow(true), {input} = w.terminal;
  front(w); input.value = line; input.dispatchEvent(new Event('input', {bubbles: true})); input.focus();
}
/** The folder that the terminal of `w` stands in, as its prompt says it, or said it before what runs there. Empty where that is not known. */
const stands = ({terminal}) => { const at = (terminal.prompt.textContent || terminal.stood || '').replace(/\s*\S\s*$/, ''); return at.startsWith('~') ? at : ''; };
/** Enters `words` as a line of the shell, in `folder`: in the terminal `like`, where it is one that is free, or another. What is not one short line
 *  stands at the prompt. */
async function runs_line(words, folder, like) {
  const free = w => w?.terminal?.idle && !w.agent && !w.terminal.input.value, old = free(like) ? like : stack().find(free), w = old ?? shellWindow(true), {terminal} = w;
  const at = stands(w), {line, runs} = await cosmic('line', {words, folder, at});
  if (!line) throw new Error('that is no line of the shell');
  // Another line, or the person, may have come first.
  if (old ? !(free(w) && stands(w) === at) : terminal.input.value) return runs_line(words, folder, like);
  front(w);
  if (runs) { terminal.input.focus(); terminal.enter(line); } else { terminal.input.value = line; terminal.input.dispatchEvent(new Event('input', {bubbles: true})); terminal.input.focus(); }
}
/** Has the person's open.tl say its rules, once and again when it has changed. Those of before count until then, and where it fails. */
let rules = null, rules_run = 0, has_rules = false;
const RULES = 'open.tl', RULES_MOST_MS = 15_000, RULES_WAIT_MS = 2000;
async function rule() {
  const run = ++rules_run;
  let said = '', wrong = '';
  try {
    if (await kernel.bytes(RULES)) {
      const hand = Object.assign(tab.hand(), {from: RULES}), text = [new TextDecoder(), new TextDecoder()];
      const program = kernel.start([RULES], {agent: hand, inside: true, env: {HOME: '/home/tab'}, out: (bytes, fd) => { const more = text[fd - 1].decode(bytes, {stream: true}); if (fd === 1) said = (said + more).slice(0, 1 << 20); else wrong = (wrong + more).slice(-2000); }});
      const late = setTimeout(() => { wrong = 'it took too long'; program.kill(); }, RULES_MOST_MS);
      try { if (await program.done) wrong ||= 'it failed'; else wrong = ''; } finally { clearTimeout(late); hand.end(); }
    }
    if (run !== rules_run) return;
    if (!wrong) { await cosmic('rules', {text: said}); has_rules = !!said; }
  } catch (error) { wrong = error.message; }
  if (wrong) note(`${RULES}: ${wrong.trim()}`);
}
/** Waits for the first rules, and not long: a click is not to stand still for them. */
const ruled = () => Promise.race([rules ??= rule(), new Promise(done => setTimeout(done, RULES_WAIT_MS))]);
/** Types `line` in a terminal where nothing runs, and enters it. */
function type(line, home = false) {
  const idle = stack().find(w => w.terminal?.idle && !w.agent);
  const w = idle ?? shellWindow(true);
  front(w); w.terminal.input.focus(); w.terminal.enter(home && idle && w.terminal.prompt.textContent.trim() !== '~ $' ? `(cd ~ && ${line})` : line);
}
/** `text`, which is Markdown, as cosmic renders it: HTML that holds no script. */
const rendered = async text => (await cosmic('markdown', {text})).html;
/** The terminal makes room for `w`, at the right edge, where there is some: it goes to the left, and is narrower where it must be. */
function aside(w) {
  // What stood somewhere goes back there by itself.
  if (placing) return;
  const main = windows.get('terminal 1')?.node, edge = w.node.offsetLeft - 16;
  if (!main || PHONE.matches || main.offsetLeft + main.offsetWidth <= edge || edge - 16 < TERMINAL_LEAST) return;
  main.style.width = Math.min(main.offsetWidth, edge - 16) + 'px'; main.style.left = edge - main.offsetWidth + 'px';
}
/** The names of the person's files. */
const names = async () => new Set((await tab.files()).map(file => file.path));
/** The guide, guide.md: its shell blocks are buttons that type them in a terminal, and its other blocks are copied: `console`, to finish and run here, and `text`, for a computer. */
async function guide(part) {
  const w = show('guide', 'Guide', 420, 640, true);
  const to = () => { if (part) [...w.body.querySelectorAll('h2')].find(one => one.textContent.endsWith(part))?.scrollIntoView(); };
  if (w.body.firstChild) return to();
  const page = el('div', null, {className: 'guide'}); w.body.append(page); aside(w);
  const got = await fetch(beside('guide.md'));
  if (!got.ok) throw new Error(`the guide did not load (${got.status})`);
  page.append(...new DOMParser().parseFromString(await rendered(await got.text()), 'text/html').body.childNodes);
  for (const block of page.querySelectorAll('pre')) {
    const line = block.textContent.trim(), runs = !!block.querySelector('.language-sh'), here = !!block.querySelector('.language-console'), does = block.previousElementSibling, says = does.textContent.replace(/:$/, '');
    const button = el('button', null, {onclick: async () => {
      try {
        if (!runs) { await navigator.clipboard.writeText(line); button.firstChild.textContent = here ? 'Copied. Paste it here, with your own words in it' : 'Copied. Paste it in a terminal of your computer'; setTimeout(() => { button.firstChild.textContent = says; }, 4000); return; }
        await story('bring'); type(line); button.classList.add('done');
      } catch (error) { note(error.message); }
    }});
    button.append(el('span', says), el('code', line));
    does.remove(); block.replaceWith(button);
  }
  to();
}
/** The chats that may take a remark on `w`: where the words are, that of the agent whose window it is, those that the person wrote to, the last one first, and the others. */
const talks_on = w => [...new Set([w, w?.agent?.talk?.w, ...desk.windows().sort((a, b) => (b.chat?.wrote ?? 0) - (a.chat?.wrote ?? 0))])].filter(one => one?.chat && !one.terminal && one.node.isConnected);
const talk_on = w => talks_on(w)[0];
/** Whether there is a talk that can take a remark on `w`, or a key for one. */
const remarked = w => !!talk_on(w) || windows.get('terminal 1')?.chat?.on === true;
/** Shows how many notes wait in each chat, in its title line, and marks the words that they are on. */
function notes_shown() {
  const all = [...windows.values()].filter(w => w.noted), ranges = all.flatMap(w => w.chat.notes).map(({range}) => range).filter(Boolean);
  for (const {noted, chat: {notes}} of all) { noted.hidden = !notes.length; noted.textContent = notes.length === 1 ? '1 note' : `${notes.length} notes`; }
  if (self.CSS?.highlights) { if (ranges.length) CSS.highlights.set('noted', new Highlight(...ranges)); else CSS.highlights.delete('noted'); }
}
/** Where what is selected in a window was written: the folder of its file, or that of the line that printed it. */
const folder_of = ({w, folder}) => folder ?? (w.terminal ? stands(w) : /^[^/].*\//.test(w.path ?? '') ? '~/' + w.path.replace(/\/[^/]*$/, '') : '~');
const {show: offered_at, remarks} = commenting({
  holds: node => [...windows.values()].find(w => w.node.contains(node)), bare,
  may: remarked, talks: w => { const all = talks_on(w).map(w => ({id: w.id, title: bare(w.name ?? w.heading())})); return all.length ? all : [{id: '', title: 'A new chat'}]; },
  adds: (id, one) => { const w = id ? talks_on().find(w => w.id === id) : talk_on() ?? chat(); if (!w) throw new Error('That chat is closed: choose who gets it.'); w.chat.adds(one); return w.id; },
  sends: id => { tab.sends(id).catch(error => note(error.message)); },
  opens: async got => {
    const named_so = await tab.meant(got.raw.trim(), folder_of(got));
    return named_so && named_so.kind !== 'folder' && (() => goes(named_so, got.raw, {about: got.w.node, ...(named_so.ruled ? {} : {why: `${named(got.w)} shows this address.`})}).catch(error => note(error.message)));
  },
  runs: got => { runs_line(got.raw, folder_of(got), got.w).catch(error => note(error.message)); },
});
const pen = marking({
  desk: $('desk'), windows: stack, title: w => bare(w.name ?? w.heading()), note, write: text => text ? kernel.write(MARKS, encoder.encode(text)) : kernel.remove(MARKS),
  read: async () => decoder.decode(await kernel.bytes(MARKS) ?? new Uint8Array()), cosmic: ask => cosmic('marks', {width: $('desk').clientWidth, height: $('desk').clientHeight, ...ask}),
  ask: words => remarks({words, from: `what I drew on the desktop, the file ${MARKS}`}),
});
/** What the page does for the talk of `w`: `number` is that of a chat, and `titled` its title. Each window has sessions of its own, as two
 *  programs cannot write the same. */
function talked(w, {number, titled}) {
  const asks = home_of(w.id) + 'asks.json';
  w.sessions = sessions_of(w.id);
  const seen = {
    w, node: w.node, window: w.id, changed: names => w.chat.changed(names), did: (text, about) => w.chat.did(text, about), judged: one => w.chat.judged(one),
    /** Takes the question `node` in, and says whether it is seen whole. */
    takes(node, forward) {
      // A chat asks over the windows.
      if (!w.terminal || !w.node.isConnected || !w.chat.busy) return false;
      if (forward) { if (!w.node.classList.contains('front')) front(w); if (node.parentNode !== w.chat.log) w.chat.add(node); w.chat.down(); }
      const words = node.querySelector('.text');
      const at = node.getBoundingClientRect(), log = w.terminal.node.getBoundingClientRect(), desk = $('desk').getBoundingClientRect();
      return at.height > 0 && words.scrollHeight <= words.clientHeight + 1 && getComputedStyle(node).visibility === 'visible' && [log, desk].every(room => at.left >= room.left - 1 && at.right <= room.right + 1 && at.top >= room.top - 1 && at.bottom <= room.bottom + 1);
    },
  };
  Object.defineProperty(seen, 'chat', {get: () => w.chat}); w.seen = seen;
  return {
    models: async () => { w.lists?.(); return (await cosmic('hello')).models; }, hear, front: id => { const at = [...windows.values()].find(w => w.id === id); if (at) front(at); }, working, answers: model => w.answers?.(model),
    reports: () => tab.reports(), report: report_judge,
    undo: path => kernel.undo(path), asked: text => { if (number) (text ? kernel.write(asks, encoder.encode(text)) : kernel.bytes(asks).then(there => there && kernel.remove(asks))).catch(error => note(error.message)); },
    question: async () => { if (!number) return null; await kernel.saving; try { return JSON.parse(decoder.decode(await kernel.bytes(asks) ?? encoder.encode('null'))); } catch { return null; } },
    elsewhere: () => in_terminal(w.sessions), held: () => [...windows.values()].some(one => one.terminal && one.agent && one.agent === w.chat.agent && !one.terminal.idle), by_person: () => { unasked = 0; w.chat.wrote = Date.now(); }, notes: () => notes_shown(), dozes: number === 1 ? 0 : 60_000,
    render: async (text, agent) => page_of(await rendered(text), await names(), agent),
    start(words, out) {
      const agent = tab.agent(null, seen);
      // What the person did not write says so: `Auto.serve` in cmd/cosmic/agent_auto.tl.
      agent.by_person = true;
      // What happened while no program of it ran is news to the next.
      agent.seen = seen.heard ??= agent.seen; agent.heard = seen.read ??= agent.heard;
      const program = kernel.start(['agent', 'rpc', '--sandbox', 'off', ...words], {agent, out, env: {HOME: '/home/tab', XDG_DATA_HOME: w.sessions}});
      agent.begin(program);
      return {agent, program};
    },
  };
}
/** The models there are a key for, as `cosmic agent model` lists them: read once for the same keys. */
let offered, keeping = Promise.resolve();
async function offers() {
  const keys = (await cosmic('hello')).models.join();
  if (offered?.keys !== keys) {
    const mine = offered = {keys, rows: keys ? agent_model(['--json']).then(([text, why]) => Object.assign(text.split('\n').filter(Boolean).map(line => JSON.parse(line)), {partly: !!why})) : Promise.resolve([])};
    // One that failed, or has a part of them alone, is asked for again.
    mine.rows.then(rows => { if ((!rows.length || rows.partly) && offered === mine) offered = null; }, () => { if (offered === mine) offered = null; });
  }
  return offered.rows;
}
/** Runs `cosmic agent model` with `words`, for what it prints and what it complains of. */
async function agent_model(words) {
  const text = [new TextDecoder(), new TextDecoder()], said = ['', ''];
  const status = await kernel.start(['agent', 'model', ...words], {env: {HOME: '/home/tab'}, out: (bytes, fd) => { said[fd - 1] += text[fd - 1].decode(bytes, {stream: true}); }}).done;
  if (status !== 0) throw new Error(said[1].replace(/^cosmic: agent: (model: )?/gm, '').trim() || 'cosmic agent model did not work');
  return said;
}
/** The person chose the model `name` for all that is new, or forgot their choice: the terminals' own talks go on with it. */
function chosen(name) {
  offered = null;
  for (const w of windows.values()) { if (w.terminal && w.chat) w.chat.picks(name); w.lists?.(); }
}
/** The list of models in the bar of the chat `w`: what is picked there answers its next message, and all that begins after it. */
function picker(w) {
  const list = el('select', null, {className: 'model', ariaLabel: 'Model that answers', hidden: true});
  let rows = [], model = null;
  const draws = () => {
    // The one that a fresh chat asks, where none has answered yet.
    const now = rows.find(row => row.model === model || row.name === model) ?? (model ? {name: model, model, provider: 'This chat'} : rows.find(row => row.fresh));
    const all = now && !rows.includes(now) ? [now, ...rows] : rows, groups = new Map();
    for (const {name, model, provider} of all) {
      if (!groups.has(provider)) groups.set(provider, el('optgroup', null, {label: {anthropic: 'Anthropic', openai: 'OpenAI', openrouter: 'OpenRouter'}[provider] ?? provider}));
      groups.get(provider).append(el('option', name, {value: name, title: model}));
    }
    list.replaceChildren(...groups.values()); list.hidden = !all.length; if (now) list.value = now.name;
  };
  w.lists = () => offers().then(got => { if (got === rows) return; rows = got; draws(); }).catch(error => note(`The list of models: ${error.message}`));
  w.answers = name => { if (name !== model) { model = name; draws(); } };
  const picks = name => { model = rows.find(row => row.name === name)?.model ?? name; w.chat.picks(name); draws(); reread(w); };
  w.sets = () => { if (w.chosen.model) picks(w.chosen.model); };
  w.settings = async () => { const names = (await offers()).map(({name}) => name), {value} = list; return names.length ? [{name: 'model', value, choices: names, lists: 'cosmic agent model', change: picks}] : []; };
  list.onchange = () => {
    const {value} = list; picks(value);
    keeping = keeping.then(() => agent_model([value])).then(() => chosen(value)).catch(error => note(error.message));
  };
  return list;
}
const hear = async (sound, type) => (await cosmic('hear', {body: to64(sound), type})).text;
/** Gives `words`, which the person said, to the agent of the window in front: that of a terminal which waits, or a chat's. Any other window has the first chat. */
function says_to_agent(words) {
  const w = [...windows.values()].find(w => w.node.classList.contains('front')), {terminal} = w ?? {};
  if (terminal && !w.agent && terminal.open_to_words()) return terminal.tells(words);
  (terminal || !w?.chat ? last_chat().then(talk) : Promise.resolve(w.chat)).then(chat => chat.say(words)).catch(error => note(error.message));
}
/** The talk with the agent: chat.js. */
function chat(number = 1, name, model, starter, fresh = !!starter) {
  const key = chat_key(number), titled = name ?? (number === 1 ? 'Chat' : `Chat ${number}`);
  // One that an agent starts takes neither the keyboard nor, on a phone, the place of the window in use.
  if (starter) still.add(key);
  const w = show(key, titled, 380, number === 1 ? 560 : 440, number === 1);
  if (w.chat) { w.chat.text.focus(); return w; }
  if (starter) { w.starter = starter; w.node.style.zIndex = ++height; }
  w.name = titled; if (number === 1) aside(w);
  w.chat = new Chat(w.body, talked(w, {number, titled}));
  if (model) w.chat.model = model;
  const more = el('button', 'New', {className: 'fresh', ariaLabel: 'New chat', onclick: () => { if (w.chat.id > 0 || w.chat.busy) another_chat(w.chat.next); else w.chat.text.focus(); }});
  w.noted = el('button', '', {className: 'noted', hidden: true, title: 'Notes that wait: send sends them', onclick: () => { front(w); w.chat.text.focus(); }});
  w.node.querySelector('.close').before(w.noted, picker(w), more);
  // The app that draws the talk stands above the field, in a window of its own as far as it knows.
  const room = el('div', null, {className: 'told'}); w.body.prepend(room);
  w.shown = teal(Object.assign(Object.create(w), {body: room, file: 'apps/chat.tl', path: w.id, title() {}}));
  w.says = async () => cosmic('talked', {lines: w.chat.session.messages()});
  w.check = () => w.shown.check(); Object.defineProperty(w, 'problems', {get: () => w.shown.problems, set() {}});
  w.gone = () => { asker.over(); w.chat.shut(); w.shown.gone(); };
  // What an agent says to one that it starts comes right after this.
  if (fresh) w.chat.id = 0;
  w.chat.open().catch(error => note(error.message));
  if (!starter) w.chat.text.focus();
  return w;
}
/** A chat that begins anew, in a window of its own. */
function another_chat(model) { return chat(free_chat(), undefined, model, undefined, true); }
/** The chat of the person's: the one that is open, or the one that was closed last, or a new one. */
async function last_chat() {
  await closed_read;
  const open = talk();
  if (open) { front([...windows.values()].find(w => w.chat === open)); open.text.focus(); return; }
  for (const [id] of [...closed].filter(([, one]) => one.kind === 'chat').sort(([, a], [, b]) => a.closed > b.closed ? -1 : 1)) if (await reopened(id)) return;
  chat();
}
/** The file of the app `name`. */
const app_file = name => /^[\p{L}\p{N}_\-]+$/u.test(name) ? `apps/${name}.tl` : null, is_app = path => /^apps\/[\p{L}\p{N}_\-]+\.tl$/u.test(path);
/** Opens the app that is the file `file`, or brings it to the front. */
async function opened(file) {
  const its = own_name(file); if (its === 'chat') { await last_chat(); return [...windows.values()].find(w => w.chat && w.chat === talk()); }
  if (its) return own(its);
  if (!is_app(file)) throw new Error(`${file} is no app: an app is a file apps/NAME.tl`);
  const there = [...windows.values()].find(w => w.file === file);
  if (there) { front(there); return there; }
  const bytes = await kernel.bytes(file);
  if (!bytes) throw new Error(`there is no app ${file}`);
  // Another may have opened it meanwhile.
  if ([...windows.values()].some(w => w.file === file)) return opened(file);
  const leaf = file.slice('apps/'.length, -'.tl'.length), name = leaf[0].toUpperCase() + leaf.slice(1).replaceAll('-', ' ');
  const w = show('app ' + file, name, 460, 520); w.node.classList.add('apps');
  return teal(Object.assign(w, {file, name, app: true}));
}
/** What an app may have looked for. */
const FIND_MOST = 200;
/** Has the window `w` be the app that is its file: see views.js. */
function teal(w) {
  const {file} = w;
  runs_app(w, kernel, {note: text => note(text, w.key), begins: list => begins(names_of(w), list, w.chosen), chose: (name, value) => { w.chosen = {...w.chosen, [name]: value}; reread(w); }, brings: {colors: (text, name) => tab.colors(text, name), checks: async editor => (await languages()).follow(editor),
    async image(path) { await kernel.saving; const bytes = await kernel.bytes(path) ?? new Uint8Array(); return `data:${raster(bytes) ?? 'image/svg+xml'};base64,${to64(bytes)}`; },
    code: (node, text, name) => colored(node, text, said => tab.colors(said, name)),
    async follows(path, hand, gives) {
      const [, window] = /^\/dev\/windows\/(\w+)\/session$/.exec(path) ?? [];
      if (!window) throw new Error(`${path} is not to be followed: want /dev/windows/ID/session`);
      return hand.act('session', {window, gives, over() {}, all: window === w.id && !!w.chat});
    },
    async markdown(text, go) { const page = new DOMParser().parseFromString(await rendered(text), 'text/html').body; if (w.chat) named_files(page, new Set((await tab.files()).map(({path}) => path))); const all = [...page.childNodes]; for (const node of all) node.markup = node.outerHTML ?? node.data; linked(page, go); return all; }},
    text: async () => { await changing; await kernel.saving; const bytes = PLAIN && own_name(file) ? null : await kernel.bytes(file); return bytes ? {text: decoder.decode(bytes)} : own_name(file) ? {text: await own_text(file), own: true} : null; },
    opens: async (hand, {what, edit: typing, window, find}) => {
      const at = window === undefined ? await opens(hand, String(what), typing === true) : [...windows.values()].find(w => w.id === window);
      if (!at && window !== undefined) throw new Error('that window is closed');
      if (window !== undefined) front(at);
      if (at && find !== undefined) seeks.open(at, [...String(find)].slice(0, FIND_MOST).join(''));
    },
    hand: own => Object.assign(tab.hand(), {page: w, own: own === true, from: `the app ${named(w)}`, talk: windows.get('chat')?.seen ?? null})});
  return w;
}
/** Opens `what` for an app, as the person pressed something there: a file, whose window this gives, a window, or a site, which `hand` asks for. */
async function opens(hand, what, typing) {
  // What the app of a chat does there.
  const [, does, name] = (hand.page?.chat ? /^(undo|key|judged):(.+)$/s.exec(what) : null) ?? [];
  if (does === 'undo') return hand.page.chat.undo(name);
  if (does === 'judged') return hand.page.chat.reports(Number(name));
  if (does === 'key' && /^\w+$/.test(name)) return void type(`cosmic key ${name}`);
  const got = await tab.meant(what);
  if (typing) return edit(got?.kind === 'file' ? got.to : what.replace(/^(\/home\/tab\/|(\.?\/)+)/, ''), undefined, true, got);
  if (Object.hasOwn(apps, what)) return void open(what);
  // What the window of machines does, as the person who pressed there: it runs a command, or ends the way out. The name of a machine has a slash after it.
  if (what === 'run:') {
    if (!hand.own || !hand.page.keeps) throw new Error("only the desktop's own editor runs a file in a terminal");
    return run_here(`cosmic ${/^[\w./-]+$/.test(hand.page.path) ? hand.page.path : `'${hand.page.path.replaceAll("'", `'\\''`)}'`}`);
  }
  if (/^(cosmic tailscale up( --exit-node=[\w.:-]*)?|exit:)$/.test(what)) {
    if (!hand.own || hand.page.key !== 'machines') throw new Error(`only the desktop's own window does that: type ${what === 'exit:' ? 'cosmic tailscale up --exit-node=' : what} in a terminal`);
    if (what !== 'exit:') return void type(what);
    await cosmic('exit', {name: ''}); return looks();
  }
  if (got?.ruled) {
    if (/^com/.test(got.kind) && !hand.own) throw new Error(`a rule of open.tl makes this ${got.kind} of it: ${got.to}`);
    // Its own `open` goes by the rules, and asks.
    return hand.own || got.kind !== 'site' ? goes(got, what) : void await hand.act('open', {what});
  }
  const site = /^https?:/.test(what) ? what : /^[\w-]+(\.[\w-]+)*\/$/.test(what) ? `http://${what}` : got?.kind === 'site' ? got.to : null;
  if (hand.own && hand.page.key === 'machines' && (site || what.endsWith('/'))) return void browse(what);
  // An agent may have written the file with this link: the address may tell the site what the agent read.
  if (hand.own && site) { if (await asker.ask(`Go to ${site.slice(0, 1000)} ?`, `The page ${named(hand.page)} has this link.`, {about: hand.page.node})) await browseOut(site); return; }
  if (site) return void await hand.act('open', {what: site});
  if (got) return goes(got);
  throw new Error(`there is no file ${what}`);
}
/** Opens `got`, which is no site, and gives its window. */
async function goes(got, line, {why, about} = {}) {
  if (got.kind === 'command') return void puts(got.to);
  // The words wait in the message box, as a line does at the prompt.
  if (got.kind === 'comment') { const w = talk_on() ?? chat(); front(w); w.chat.adds({words: bare(line), from: 'what I opened'}); w.chat.keeps(got.to); w.chat.text.focus(); return; }
  if (got.kind === 'site') { if (await asker.ask(`Go to ${got.to.slice(0, 1000)} ?`, why ?? `The rules of ${RULES} give this address.`, {about})) await browseOut(got.to); return; }
  if (got.kind === 'folder') throw new Error(`${got.to || 'the home directory'} is a folder`);
  return visit(got.to, undefined, got);
}
/** Opens the name that a person pressed with Cmd or Ctrl, in what `w` shows. `spot` is the text around that place. */
async function follows(w, {before, after, at}) {
  await ruled();
  const got = await cosmic('meant', {before, after, at: at ?? `~/${(w.path ?? w.file)?.replace(/[^/]*$/, '') ?? ''}`});
  // A program may have printed it: the address may tell the site what that program read.
  if (got.kind) await goes(got, before + after, {about: w.node, ...(got.ruled ? {} : {why: `${named(w)} shows this address.`})});
}
/** Has the times of `page`, which cosmic made of Markdown, say how long ago they were, and its links do `go`, with where they lead. None stays a link, which a browser opens by other ways than a click. */
function linked(page, go) {
  timed(page);
  for (const link of page.querySelectorAll('a')) { const to = link.getAttribute('href') ?? '', button = el('button', null, {className: 'link', title: to, onclick: () => go(to)}); button.append(...link.childNodes); link.replaceWith(button); }
}
/** What an agent said, from `html` that cosmic made of it: the names of files open them. */
function page_of(html, files, agent) {
  const page = new DOMParser().parseFromString(html, 'text/html').body;
  named_files(page, files);
  linked(page, to => {
    // What an agent wrote may tell the site what the agent read.
    if (/^https?:/.test(to)) asker.ask(`Go to ${to.slice(0, 1000)} ?`, 'The agent wrote this link.').then(yes => { if (yes) return browseOut(to); }).catch(error => note(error.message));
    else if (!/^(\w+:|#)/.test(to)) shown_file(decodeURIComponent(to.replace(/^(\.?\/)+/, ''))).catch(error => note(error.message));
  });
  return [...page.childNodes];
}
/** Has each name of one of `files` in the words of `page` open that. */
function named_files(page, files) {
  const walk = document.createTreeWalker(page, NodeFilter.SHOW_TEXT), texts = [];
  while (walk.nextNode()) if (!walk.currentNode.parentElement.closest('a, pre')) texts.push(walk.currentNode);
  for (const node of texts) {
    // A word may be as long as the text, so each is looked at once. A point behind it ends a sentence.
    const named = part => { const [, path] = part.length < 1000 && /^(?:\/home\/tab\/|[.\/-]*\/)?(.*\.\w+)\.*$/.exec(part) || []; return files.has(path) ? path : null; };
    const parts = node.data.split(/([\w.\/-]+)/), paths = parts.map((part, i) => i % 2 ? named(part) : null);
    if (!paths.some(Boolean)) continue;
    node.replaceWith(...parts.flatMap((part, i) => { const path = paths[i], name = path && part.replace(/\.+$/, ''); return path ? [el('button', name, {className: 'name', onclick: () => shown_file(path).catch(error => note(error.message))}), part.slice(name.length)] : [part]; }));
  }
}
/** Brings the file `path` to the front: the drawing that it is, or a window that shows it. */
async function shown_file(path) {
  const w = [...windows.values()].find(w => w.file === path && w.path === undefined);
  if (w) return front(w);
  await kernel.saving;
  const real = (await kernel.held(path))?.path, wrote = (await cosmic('files')).files.find(file => file.path === real)?.agent;
  await visit(path, wrote ? talk()?.agent ?? undefined : undefined);
}
/** Shows a file that changed anew in the windows where it is. */
async function changed(path) {
  for (const w of running()) {
    if (w.file === path) {
      if (w.rest) { w.draws(); continue; }
      const bytes = await kernel.bytes(path), html = bytes && decoder.decode(bytes);
      if (bytes && html !== w.html) { w.html = html; w.draws(w.name, html); }
    }
  }
}

// --- pages of tailnet machines, each in a frame with an origin of its own ----------------------
/** Reads `url`, of the tab's own files or of a site of the tailnet or the tunnel, as `init` says: method, headers, body, `from` (the
 *  site whose page asks, or `agent`, which is told by `leads` of another site that it is sent to), `page` (it is to be shown). An address as it was typed may lack the
 *  scheme, which cosmic finds. */
async function read(url, {method, headers, body, from, page, at} = {}) {
  const bare = !/^(\w+:\/\/|tab:)/.test(url), to = new URL(bare ? 'http://' + url.trim() : url);
  // As the browser reads it, an international name in its ASCII form, but with the port that was typed, also where it is http's own.
  const port = to.port || /^[/\\]*[^/?#\\]*:0*80(?=[/?#\\]|$)/.test(url.trim().replace(/[\t\r\n]/g, '')) ? ':' + (to.port || 80) : '', user = to.username || to.password ? `${to.username}:${to.password}@` : '';
  const href = bare ? user + to.hostname + port + to.pathname + to.search + to.hash : to.href;
  if (to.protocol === 'tab:') { const got = await cosmic('read', {path: decodeURIComponent(to.pathname.slice(1))}); return {status: 200, type: got.type, bytes: new Uint8Array(await got.blob.arrayBuffer()), url}; }
  if (!/^https?:$/.test(to.protocol)) throw new Error('Only http and https sites open here.');
  const got = await cosmic('fetch', {url: href, method: method === undefined ? undefined : String(method), headers, from, page, at, body: body == null ? undefined : to64(body)});
  // The node and the browser must read the address as the same site, or one could pass for another.
  if (new URL(got.url).origin !== got.site) throw new Error('an address that can be read in two ways: ' + got.url);
  return {status: got.status, type: got.type, bytes: from64(got.body), url: got.url, headers: got.headers, cookies: got.cookies, from: got.from, leads: got.leads};
}
/** `url` with no user and password, for a title, which agents read. */
const unsigned = url => url.replace(/^(\w+:\/\/)?[^/?#]*@/, '$1');
/** Whether `host` opens here: the tailnet has it, or the WireGuard tunnel or an exit node carries it. */
const known = async host => await kernel.route(plain(host)) === 'node';
const pieces = new Map();
/** The most letters of what a script that an agent tries gives back, and of a message to an agent. */
const SENT_MOST = 1 << 16;
/** The most bytes of one part of a report, which the store takes three of. */
const REPORT_MOST = 30000;
const BODY_MOST = 4 << 20;
let sites = 0;
/** What one page may have at a time, and up to how many windows a page may open more. */
const DRAWN = 'tab:/drawn', SELECTED_MOST = 4000, STREAMS_MOST = 6, ASKING_MOST = 64, APART_MOST = 8;
/** How many streams each site has not begun yet. */
const beginning = new Map();
/** Whether the page `html` has the colors of the desktop from the start: it uses them, or has no style of its own. */
const wears = html => /var\(--|<c-/.test(html) || !/<style|\sstyle\s*=|stylesheet/i.test(html);
/** How long a script may take that an agent tries in its drawing. */
const TRY_MS = 10_000;
told.add(() => { for (const w of windows.values()) w.dressed?.(); });
/** The headers that a frame's page asked for, as text. */
const heads = given => Object.fromEntries(Object.entries(given ?? {}).slice(0, 40).map(([name, value]) => [name, String(value).slice(0, 8192)]));
const open_out = url => { window.open(url, '_blank', 'noopener,noreferrer'); };
/** A window that shows `url`, or, with `html`, a page that `agent` drew. */
function browse(url, from, {agent, title, html, id} = {}) {
  const w = marked(show('site ' + ++sites, url, 780, 560, false, id), agent), past = w.past = [], plain = /^tab:/, is_drawn = html !== undefined;
  let drawn = html, settled = Promise.resolve();
  const tools = el('div', null, {className: 'tools'}), back = el('button', '←', {ariaLabel: 'Back'}), again = el('button', '↻', {ariaLabel: 'Load again'});
  const where = el('input', null, {ariaLabel: 'Address', spellcheck: false, autocapitalize: 'off'}), keep = el('button', 'Keep');
  tools.append(back, again, where, keep);
  let frame, now, turn = 0, holds_on;
  // The page and, below it, the one before, which is only seen, until the page is painted: the window is never blank between them.
  const frames = el('div', null, {className: 'frames'});
  const appears = () => { clearTimeout(holds_on); holds_on = undefined; frame.classList.remove('unseen'); for (const one of [...frames.children]) if (one !== frame) one.remove(); };
  w.kind = () => { const at = now?.url ?? url; return is_drawn && at === DRAWN ? 'drawing' : plain.test(at) ? 'file' : 'site'; };
  w.site = () => { const at = now?.url ?? url; return plain.test(at) ? '' : URL.canParse(at) ? new URL(at).origin : at; };
  w.says = async () => { await settled; return {type: now?.type ?? '', body: to64(now?.bytes ?? new Uint8Array())}; };
  // What the page has to say, where an agent wrote it: see `tool` in frame.html.
  let port_now = null, measured = null;
  w.problems = [];
  w.dressed = () => { if (w.tools) port_now?.postMessage({look: variables()}); };
  // A frame looks in its page itself. Another page in it gets no words that the person typed for the one before.
  let finds_in = null;
  w.framed = true;
  w.finds = says => {
    if (w.tools && w.runs_it === false) return null;
    const sent = find => port_now?.postMessage({find});
    finds_in = says;
    return {look: text => sent({text}), go: step => sent({step}), drop: () => { finds_in = null; sent({}); }};
  };
  /** What is wrong with the drawing: what its scripts raised, and what does not fit. */
  w.check = async () => {
    await settled;
    const size = await new Promise(done => { measured = done; const late = Date.now() + 2500, ask = () => { if (port_now) port_now.postMessage({measure: true}); else if (Date.now() < late) setTimeout(ask, 30); }; ask(); setTimeout(() => done(null), 2500); });
    measured = null;
    const out = [...w.problems];
    if (!size) out.push('the page did not finish in 2.5 s'); else if (size[0] > size[2] + 2 || size[1] > size[3] + 2) out.push(`the page is ${size[0]}x${size[1]} and its window shows ${size[2]}x${size[3]} of it: the rest is scrolled to`);
    return out;
  };
  let tried = null, tries = 0;
  /** Runs `js` in the page, and tells what it gives and what the page shows then. */
  w.tries = async js => {
    const got = await sent({js});
    if (got.value?.length > SENT_MOST) throw new Error('the script returned more than 64 KB: return less');
    return {...(got.value === undefined ? {} : {value: String(got.value)}), text: String(got.text).slice(0, SENT_MOST), problems: [...w.problems]};
  };
  /** A picture of the page, which it draws of itself. */
  w.pictured = async () => {
    const {value} = await sent({picture: true}), [, type, body] = /^data:(image\/(?:png|jpeg));base64,([A-Za-z0-9+/=]{1,400000})$/.exec(value) ?? [];
    if (!type) throw new Error('the page gave no picture');
    return {type, body};
  };
  const sent = async what => {
    if (w.runs_it === false) throw new Error('the scripts of this page do not run in this browser');
    if (tried) throw new Error('a script runs in that page already');
    const id = ++tries; let watch;
    try {
      const got = await new Promise((done, fail) => {
        tried = {id, done, fail};
        // It may have gone to a site meanwhile, where nothing of an agent's runs.
        const ask = () => { if (tried?.id !== id) return; if (w.kind() !== 'drawing') fail(new Error('that window shows a site now')); else if (port_now) port_now.postMessage({script: id, ...what}); else setTimeout(ask, 30); };
        settled.then(ask); setTimeout(() => fail(new Error(`the script did not end in ${TRY_MS / 1000} s`)), TRY_MS);
        watch = setInterval(() => { if (!w.node.isConnected) fail(new Error('the window was closed')); }, 200);
      });
      if (got.error !== undefined) throw new Error(String(got.error).slice(0, 2000));
      return got;
    } finally { clearInterval(watch); if (tried?.id === id) tried = null; }
  };
  /** Who asks the person where a page leads to another site. */
  let helper = null, noes = 0;
  const hand = () => helper ??= Object.assign(tab.hand(), {page: w, from: `the page ${named(w)}`, noes}), rests = () => { helper?.end(); noes = helper?.noes ?? noes; helper = null; };
  w.draws = (title, html) => { w.name = title; drawn = html; go(DRAWN); };
  const go = (...how) => settled = goes(...how);
  async function goes(next, init = {}, going = true) {
    const mine = ++turn, began = performance.now(); rests();
    where.value = next; if (!plain.test(next)) w.title('Loading ' + unsigned(next)); keep.textContent = 'Keep';
    let page;
    if (is_drawn && next === DRAWN) page = {type: 'text/html', bytes: encoder.encode(drawn), url: DRAWN};
    else try {
      page = await read(next, {...init, page: true});
      // An agent, or a page of the desktop's own, goes on to another site only where the person lets it.
      for (let times = 0; page.leads && mine === turn; times++) {
        if (times === 8) throw new Error('too many redirects');
        const to = new URL(page.leads);
        w.title(unsigned(page.url));
        await hand().reach(...reached(to), {about: w.node});
        if (mine === turn) page = await read(to.href, {from: 'agent', page: true});
      }
    } catch (error) { page = {type: 'text/plain', bytes: encoder.encode(error.message), url: next, failed: true}; }
    if (mine !== turn) return;
    // Its components are put in as it is shown: the file keeps their tags.
    let wrong = [];
    if (plain.test(page.url) && /html/.test(page.type) && page.bytes.length < BODY_MOST) {
      const text = page.text = decoder.decode(page.bytes);
      if (/<c-/i.test(text)) { try { const {html, problems} = await cosmic('components', {html: text}); page.bytes = encoder.encode(html); wrong = problems; } catch (error) { wrong = [`its components: ${error.message}`]; } }
      if (mine !== turn) return;
    }
    const site = !page.failed && URL.canParse(page.url) && /^https?:$/.test(new URL(page.url).protocol) ? new URL(page.url).origin : null;
    const wired = site === null && !page.failed && /html/.test(page.type);
    // From here on nothing waits until the frame is another: the page before never acts as this one.
    if (wired) await governed();
    if (mine !== turn) return;
    if (!going) past.pop();
    past.push({url: page.url, from: page.from ?? init.from});
    now?.over.abort();
    const was = w.site(); page.over = new AbortController(); now = page; port_now = null; tried?.fail(new Error('the page changed before the script ended'));
    where.value = page.url === DRAWN ? '' : page.url; tools.hidden = w.kind() === 'drawing'; w.title(w.kind() === 'drawing' ? w.name : unsigned(page.url));
    // No allow-same-origin: the page gets an origin that is no one's, not this one, which holds the keys.
    const fresh = el('iframe', null, {title: page.url, referrerPolicy: 'no-referrer'});
    // One of an agent's lies in a frame that takes its connections from it: see `hold` there.
    w.tools = wired; w.runs_it = null;
    if (wired) fresh.src = beside('frame.html?held'); else { fresh.setAttribute('sandbox', 'allow-scripts allow-forms'); fresh.src = beside('frame.html'); }
    // The streams of the page, by its own number: `{stream}` with the node's, once it has begun.
    const opened = new Map(), heard = new Set();
    let asking = 0, leaving = false;
    const laid = performance.now();
    fresh.over = () => { for (const {stream} of opened.values()) if (stream !== undefined) { pieces.delete(stream); cosmic('unstream', {stream}).catch(() => {}); } opened.clear(); };
    fresh.onload = () => {
      fresh.onload = null;
      const {port1: port, port2} = new MessageChannel();
      port.onmessage = async ({data}) => {
        if (fresh !== frame) return;
        // Each is said once: a page that found its way to the port says no more by it.
        if ((data.ready || data.still) && heard.has(data.ready ? 'ready' : 'still')) return;
        if (data.ready || data.still) heard.add(data.ready ? 'ready' : 'still');
        if (data.painted) return appears();
        // A yes is for this text alone: the window may show another page next.
        if (data.ready) w.runs_it = walled(fresh) || w.let_run === new TextDecoder().decode(page.bytes);
        if (data.ready) { Measure.event('page', w.kind(), performance.now() - began, {bytes: page.bytes.length, framed: performance.now() - laid, ok: !page.failed}); port_now = port; w.problems = [...wrong]; port.postMessage({draw: {url: page.url, tools: wired, stands: wired && !w.runs_it, look: wired ? {variables: variables(), dress: w.kind() === 'drawing' || wears(page.text ?? new TextDecoder().decode(page.bytes))} : null, type: page.type, bytes: page.bytes, cookies: page.cookies, finder: String(finder), pictures: String(imaged)}}); finds_in?.({other: true}); }
        // A page that takes the keyboard by this has it already.
        // What the page says is selected: its own word for it, so no button runs that.
        else if (data.selected) { const {words, x, y} = data.selected, box = fresh.getBoundingClientRect(), raw = String(words).slice(0, SELECTED_MOST), scale = box.width / fresh.offsetWidth; if (document.activeElement === fresh && w.node.classList.contains('front')) offered_at(raw.trim() ? {words: bare(raw), raw, w, framed: true, from: `in window ${w.id}, ${JSON.stringify(w.name ?? w.heading())}`, at: {right: box.left + Math.min(Math.max(0, Number(x) * scale || 0), box.width), bottom: box.top + Math.min(Math.max(0, Number(y) * scale || 0), box.height)}} : null); }
        else if (data.finds) { if (document.activeElement === fresh && w.node.classList.contains('front')) seeks.open(w); }
        else if (data.found) finds_in?.({count: Number(data.found.count) || 0, now: Number(data.found.now) || 0, more: data.found.more === true});
        else if (data.problem) { if (wired && w.problems.length < 20) w.problems.push(String(data.problem).slice(0, 500)); }
        else if (data.script) { if (tried?.id === data.script) tried.done(data); }
        else if (data.still && !w.runs_it) {
          if (w.problems.length < 20) w.problems.push('its scripts do not run: this browser cannot stop them from sending what they read to other hosts, so draw what stands still');
          const anyway = el('button', 'Run them anyway'), note = el('p', 'This browser cannot stop the scripts of a page from sending what they read to other hosts, so they are off. Chrome can, from version 152; if this is Chrome, load the desktop again. ', {className: 'soft still'});
          anyway.onclick = event => { if (event.isTrusted) { w.let_run = new TextDecoder().decode(page.bytes); again.onclick(); } };
          note.append(anyway); w.body.append(note);
        }
        else if (data.measured) measured?.(data.measured.map(Number));
        else if (data.title && w.kind() !== 'drawing') w.title(String(data.title).slice(0, 200));
        else if (data.go) {
          // The frame's page wrote this, whatever it says. A form goes to its own site alone.
          if (!URL.canParse(data.go)) return;
          const to = new URL(data.go), form = data.method === 'POST';
          if (!/^https?:$/.test(to.protocol)) return w.title('Not opened: ' + to.href);
          if (form) {
            if (to.origin !== site) return w.title('A form to another site was not sent: ' + to.origin);
            if (!(data.body?.length <= BODY_MOST)) return w.title('The form is too big.');
            return go(to.href, {method: 'POST', headers: {'content-type': String(data.type)}, body: data.body, from: site});
          }
          // A file's page, which a program or an agent may have written, goes nowhere by itself.
          if (site === null && !(await hosts.has(...reached(to)) && await known(to.hostname))) {
            if (leaving) return;
            leaving = true;
            const text = `Go to ${to.href.slice(0, 1000)} ?`, why = `The page ${named(w)} wants to leave for it.`;
            const yes = await (w.agent ? w.agent.leave(text, why, w.node, {to}) : asker.ask(text, why, {about: w.node}));
            // A page that was told no is not heard again.
            leaving = yes === false;
            if (!yes) return;
          }
          if (fresh !== frame) return;
          // A site that the node does not reach is the browser's to open, in a tab that knows nothing of this one.
          if (to.origin !== site && !await known(to.hostname)) return void open_out(to.href);
          if (data.apart) { if ([...windows.values()].filter(one => one.key.startsWith('site ')).length < APART_MOST) browse(to.href, site ?? 'agent'); } else go(to.href, {from: site ?? 'agent'});
        } else if (data.at) {
          if (URL.canParse(data.at) && new URL(data.at).origin === site) { where.value = data.at; past.at(-1).url = data.at; }
        } else if (data.cookie) {
          if (site !== null) cosmic('cookie', {url: page.url, line: String(data.cookie).slice(0, 4096)}).catch(() => {});
        } else if (data.stream) {
          const id = Number(data.stream), end = () => { opened.delete(id); port.postMessage({stream: id, end: true}); };
          if (opened.has(id)) return;
          if (site === null || opened.size >= STREAMS_MOST || (beginning.get(site) ?? 0) >= STREAMS_MOST) return end();
          // One that was given up is still asked for until the site answers, and counts as long.
          const mine = {}; opened.set(id, mine); beginning.set(site, (beginning.get(site) ?? 0) + 1);
          const settled = () => { const left = beginning.get(site) - 1; if (left) beginning.set(site, left); else beginning.delete(site); };
          try {
            const got = await cosmic('stream', {url: String(data.url), headers: heads(data.headers), from: site}).finally(settled);
            if (fresh !== frame || opened.get(id) !== mine) return void cosmic('unstream', {stream: got.stream}).catch(() => {});
            mine.stream = got.stream;
            port.postMessage({stream: id, begun: {status: got.status, type: got.type}});
            pieces.set(got.stream, bytes => bytes ? port.postMessage({stream: id, bytes}) : end());
          } catch { if (opened.get(id) === mine) end(); }
        } else if (data.stop) {
          const id = Number(data.stop), stream = opened.get(id)?.stream;
          opened.delete(id);
          if (stream !== undefined) { pieces.delete(stream); cosmic('unstream', {stream}).catch(() => {}); }
        } else if (data.id) {
          try {
            if (site === null || new URL(data.url).origin !== site || (data.body?.length ?? 0) > BODY_MOST || asking >= ASKING_MOST) throw null;
            asking++;
            const got = await read(String(data.url), {method: String(data.method ?? 'GET'), headers: heads(data.headers), body: data.body, from: site, at: past.at(-1).url}).finally(() => { asking--; });
            port.postMessage({id: data.id, ...got});
          } catch { port.postMessage({id: data.id, error: 'not reached'}); }
        }
      };
      fresh.contentWindow.postMessage('open', '*', [port2]);
    };
    w.body.querySelector('.still')?.remove(); frame?.over(); frame = fresh; port_now = null;
    // Nothing of one site stands under the address of another.
    if (was !== w.site()) frames.replaceChildren();
    for (const one of [...frames.children]) if (one.classList.contains('unseen')) one.remove(); else one.inert = true;
    fresh.className = 'unseen'; frames.append(fresh); holds_on ??= setTimeout(appears, HOLD_MS);
  }
  back.onclick = () => { if (past.length > 1) { past.pop(); const {url: to, from} = past.at(-1); go(to, {from}, false); } };
  again.onclick = () => { rests(); noes = 0; go(past.at(-1)?.url ?? where.value, {from: past.at(-1)?.from}, false); };
  where.onkeydown = event => { if (event.key === 'Enter') { rests(); noes = 0; go(where.value); } };
  keep.onclick = async () => {
    if (!now) return;
    const to = new URL(now.url), leaf = (to.hostname.split('.')[0] + to.pathname).replace(/\/$/, '').replace(/[^\w.\-]+/g, '-');
    const end = /html/.test(now.type) && !/\.html?$/.test(leaf) ? '.html' : /^text\/plain/.test(now.type) && !/\.\w+$/.test(leaf) ? '.txt' : '';
    try { await tab.write(leaf + end, now.bytes); keep.textContent = 'Kept'; } catch (error) { w.title(error.message); }
  };
  w.gone = () => { turn++; frame?.over(); rests(); };
  w.body.append(tools, frames);
  if (is_drawn) w.draws(title, html); else go(url, {from});
  return w;
}

/** How long the galaxy turns before the desktop is there, in milliseconds: on a first visit, and for whoever has seen it or comes to ask for an invite. */
const LINGER = 6600, LINGER_AGAIN = 900;
const seen_before = localStorage['galaxy.seen'] === 'yes';
let hurry = seen_before || ASKS;
if (!seen_before) $('loading').classList.add('first');
/** Over once the galaxy has turned for a while, however fast the page loads: at once for whoever presses a key or taps, and where nothing moves. */
const lingered = new Promise(done => {
  if (matchMedia('(prefers-reduced-motion: reduce)').matches || document.hidden) return done();
  setTimeout(done, (hurry ? LINGER_AGAIN : LINGER) - performance.now());
  for (const what of ['keydown', 'pointerdown']) addEventListener(what, () => { if (!heaven.opened()) hurry = true; done(); }, {once: true, capture: true});
});
async function land() {
  // The site answers an address that it has no page for with this one.
  if (NAME === null) return splash('Nothing is here', 'No page has this address.', 'To the desktop', () => location.assign('/'));
  // Loaded again, since the other tab may have another version of the page, or another store; but a link's key, which is held in
  // this page alone, would be lost.
  if (!await hold()) return splash('Open in another tab', 'This page is open in another tab. Close that tab, then try again here.', 'Try again', () => invited() ? begin() : location.reload());
  early();
  const [first] = await stores(), store = first?.whole ? first : null;
  // What was left where a store was made, or erased, and that was cut off.
  await clear(store?.name);
  if (!store) {
    Object.assign(keep, {pool: `${BASE}-${Date.now()}`, key: crypto.getRandomValues(new Uint8Array(32))});
    return desktop(true);
  }
  // One from before a store had a key.
  if (!store.lock && !store.key) {
    await lingered;
    return splash('A new version', 'The files in this tab are from an older version of the desktop, which this one does not open. Start over erases them, and gives you a new desktop.', '', null, true);
  }
  Object.assign(keep, {pool: store.name, lock: store.lock});
  if (tab.locked()) {
    // A change of the lock was cut off: the key still lies open beside it.
    let wrong = '';
    if (store.key) await new Promise((done, fail) => {
      const one = new Worker(beside('worker.js'), {type: 'module'}), ends = error => { one.terminate(); if (error) fail(new Error(error)); else done(); };
      one.onmessage = ({data}) => ends(data.error ?? data.value.left); one.onerror = event => ends(event.message || 'the worker did not start');
      one.postMessage({do: 'relock', pool: keep.pool, other: 'key'});
    }).catch(error => { wrong = `The key still lies open in this browser, as it could not be erased: ${error.message}`; });
    await lingered;
    return splash('This tab is locked', wrong, 'Unlock with your passkey', async () => {
      $('note').textContent = ''; $('act').disabled = true;
      try { keep.key = await Lock.open(); $('note').textContent = 'Opening…'; await desktop(); } catch (error) {
        if (worker) return note(error.message);
        $('note').textContent = error.name === 'NotAllowedError' ? 'The passkey was not given.' : error.message || 'This passkey does not open the store.';
      } finally { $('act').disabled = false; }
    }, true);
  }
  keep.key = from64(store.key);
  await desktop();
}
/** What names the desktop in the cosmic that serves this page, or undefined. */
const carried = () => document.documentElement.dataset.carries;
/** Opens the desktop that the cosmic which serves this page carries, where this browser has none. */
async function arrive() {
  if (!(await cosmic('empty')).empty) return;
  await lingered;
  splash('Your desktop is in this cosmic', 'Its key opens it in this browser, and you go on where you were.', 'Open', null);
  const {unpack} = await import('./carry.js');
  await unpack(cosmic, {name: carried(), act: $('act'), say: text => { $('note').textContent = text; }, seal: tab.unsealed() ? async () => { if (!tab.locked()) await tab.lock(); } : null});
  // Nothing begins on what is left of one that did not come whole.
  await cosmic('empty');
}
let landing = null;
function begin() { landing ??= land().catch(error => splash('The tab did not start', error.message, 'Load again', () => location.reload(), !(error instanceof Unloaded))).finally(() => { landing = null; }); }
phone($('desk'), {all: () => [...windows.values()], front, opens: {'+ Terminal': () => open('another'), '+ Agent': () => open('agent'), Files: () => open('files'), Search: () => open('search')}}); taps($('desk'), {front: () => [...windows.values()].find(w => w.node.classList.contains('front')), ruled: () => has_rules, offer: async tapped => { await ruled(); return cosmic('tap', tapped); }, remark: w => remarked(w) ? line => remarks({words: bare(line), from: `in the terminal of window ${w.id}`, w}) : null}); follow($('desk'), (node, spot) => follows([...windows.values()].find(w => w.node.contains(node)), spot).catch(error => note(error.message))); speaks($('desk'), {hear, say: says_to_agent}); begin();

dropping({
  ready: () => Boolean(scene) && $('gate').hidden, taken: async () => (await cosmic('files')).files.map(file => file.path), write: tab.write, view,
  terminal: node => [...windows.values()].find(w => w.terminal && w.node.contains(node))?.terminal,
  files: () => open('files'), refused: text => { note(text); open('log'); },
});

// A test drives the page through this, on the loopback alone.
if (LOCAL) self.tab = {whole: tab, report_judge, edit, locked: tab.locked, leave_open: tab.leave_open, ask_for_invite: tab.ask_for_invite, cosmic, browse, open, kernel, desk, front: () => shellWindow().terminal};
