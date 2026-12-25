// The page's part of a program's system calls: it starts programs, joins their streams to the tailnet, to the browser's
// own fetch or to one another, and keeps their files.
import {kept_from_agents} from './agent.js';
import {Runs} from './runs.js';
const encoder = new TextEncoder(), decoder = new TextDecoder();
export const from64 = text => Uint8Array.fromBase64?.(text) ?? Uint8Array.from(atob(text), c => c.charCodeAt(0));
export function to64(bytes) {
  if (bytes.toBase64) return bytes.toBase64();
  let text = '';
  for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
  return btoa(text);
}
/** The companies whose models `cosmic agent` asks (cmd/cosmic/tabos/ways.tl): where they are, and the variable of a program that holds
 *  a word in place of the key. */
const MODELS = {ANTHROPIC_API_KEY: 'api.anthropic.com', OPENAI_API_KEY: 'api.openai.com', OPENROUTER_API_KEY: 'openrouter.ai'};
// What a browser sets itself, or takes for a reason to ask the other site first.
const OWN_HEADERS = /^(host|connection|content-length|transfer-encoding|accept-encoding|user-agent|expect|te|keep-alive|upgrade|origin|referer|cookie|sec-.*|proxy-.*)$/;
/** The socket at which an agent finds the desktop, and the file that tells it so, beside the person's own servers; and the socket at which
 *  `cosmic tailscale` finds the tab's node, tailscaled's own. */
const DESKTOP = '/run/desktop.sock', TAILSCALED = '/var/run/tailscale/tailscaled.sock', SERVERS = '/run/servers.json', HERE = '/home/tab/', HOME = '/root/', BUILDS = '/root/.cache/cosmic/build/cache.db';
const REQUEST_MOST = 32 << 20, FILE_MOST = 24 << 20, SEND_MOST = 1 << 20, BUILDS_MOST_MS = 120_000, BUILDS_PART = 20 << 20;

/** Whether `host` is where a company's models are, which an agent itself reaches and what it starts does not. */
export const models = host => Object.values(MODELS).includes(host);

const joined = parts => {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) { all.set(part, at); at += part.length; }
  return all;
};

/** What of a repository an agent changes as it works in it: the rest, as where it pushes and what its hooks run, is asked for. */
const WORKS = /\.git\/(objects|refs|logs)\/|\.git\/(index|HEAD|ORIG_HEAD|FETCH_HEAD|MERGE_HEAD|MERGE_MSG|COMMIT_EDITMSG|packed-refs|shallow)(\.lock)?$/;
/** What is lost where it is removed, and what says which commits are the person's. */
const HELD = /(^|\/)(objects\/(?!info\/)|logs\/)/, REFS = /\.git\/(refs\/|HEAD$|packed-refs$)/;
/** What git shows of files. */
const SHOWS = new Set(['show', 'diff', 'log', 'blame', 'grep', 'cat-file', 'archive', 'stash', 'format-patch']);
/** The commands that run what a file holds, and what is no program. */
const RUNNERS = new Set(['repl', 'run', 'sh', 'test', 'build', '-e']), DATA = /\.(html?|css|md|txt|json|csv|tsv|svg|png|jpe?g|gif|webp|pdf|db|sqlite)$/i;
/** Whether a shell would read the name `path` as more than one word. */
const odd = path => /[\s'"`$;&|()<>\\]/.test(path);
/** Whether what is in `path` may be a program. */
const runs = path => !DATA.test(path) && !/(^|\/)\.git\//.test(path);
const MARKS_MOST = 20_000, VERSIONS = 5;
/** Where the version of a file that the person had is kept, once an agent changes it. */
export const before = path => '.old/' + path;
/** Where an older one goes. */
const version = (path, number) => `.old/.${number}/${path}`;

/** The folder, with its slash, of the repository that `path` is a file of git's own in, or null. */
const base_of = path => /^(|.*?\/)\.git\//.exec(path)?.[1] ?? null;
/** A number that differs for most bytes that do. */
const sum = bytes => { let sum = 0; for (const byte of bytes) sum = (Math.imul(sum, 31) + byte) | 0; return sum; };

/** Whether the directory `at` is in a clone of cosmic, one of the `files`. */
function cosmics(at, files) {
  const names = new Set(files.map(([name]) => name));
  if (!(at + '/').startsWith(HERE)) return false;
  for (let base = (at + '/').slice(HERE.length); ; base = base.replace(/[^/]*\/$/, '')) {
    if (names.has(base + 'cmd/cosmic/main.tl') && names.has(base + 'bin/zig')) return true;
    if (!base) return false;
  }
}

export class Kernel {
  /** `cosmic(what, more)` asks the tab's own program, and `command` is the command line (parts.js). */
  constructor(cosmic, command) { Object.assign(this, {cosmic, command, conns: new Map(), early: [], dialing: 0, live: new Set(), files: new Map(), homes: new Set(), saving: Promise.resolve(), marks: new Map(), known: false}); }

  /** What a connection of the tailnet has to say. */
  conn({conn, body, why}) {
    const take = this.conns.get(conn);
    if (take) take(body == null ? null : from64(body), why); else if (this.dialing) this.early.push({conn, body, why});
    if (take && body == null) this.conns.delete(conn);
  }

  /** Ends every connection: the tab's node is gone. */
  cut() { for (const take of this.conns.values()) take(null, 'the tab left the tailnet'); this.conns.clear(); this.early = []; this.dialing = 0; }

  /** The tab's files, each read once for each time it was written. */
  async home() {
    await this.saving;
    // What is written or removed while the files are read.
    const late = new Map(); this.homes.add(late);
    try {
      const {files} = await this.cosmic('files'), now = new Map();
      for (const {path, at, size, mode} of files) {
        const was = this.files.get(path);
        const bytes = was?.at === at && was.bytes.length === size ? was.bytes : await this.bytes(path);
        // One may go while the others are read.
        if (bytes) now.set(path, {at, bytes, mode, sum: was?.bytes === bytes ? was.sum : undefined});
      }
      for (const [path, file] of late) if (file) now.set(path, file); else now.delete(path);
      this.files = now;
      return [...now].map(([path, {bytes, mode}]) => [path, bytes, mode]);
    } finally { this.homes.delete(late); }
  }
  /** Does `work` once all that was written before is kept, and before what comes after. */
  next(work) { const done = this.saving.then(work); this.saving = done.catch(() => {}); return done; }
  /** Writes a file, and gives it to every running program but `from`, which wrote it. */
  write(path, bytes, from) { return this.next(() => this.put(path, bytes, from)); }
  remove(path, from) { return this.next(() => this.drop(path, from)); }
  /** `doubt`: 'same' where `path` was an agent's and `bytes` are, or whether `from`, of the person's, may have run what an agent wrote, or `bytes` may be an agent's. */
  async put(path, bytes, from, doubt = !!from && !from.inside && this.mixes(from), mode = undefined) {
    if (bytes.length > FILE_MOST) throw new Error('a file here holds 24 MB at most');
    if (from?.inside) await this.keep(path, from);
    // What the person changes is theirs again, which is noted before it is so; what a program of theirs wrote that may run an
    // agent's code is in doubt.
    if (from?.inside) { this.mark(path, this.marks.get(path) === 'drawn' ? 'drawn' : 'agent'); this.trusted?.clear(); const base = base_of(path); if (base !== null) this.mark(base + '.git', 'holds'); }
    else if (doubt === 'same') { /* An agent's still, with another mode say. */ } else if (doubt) this.mark(path, 'doubt');
    else if (this.marks.has(path) && !(this.marks.get(path) === 'mine' && !from)) { this.mark(path, null); await this.store(); }
    await this.cosmic('write', {path, body: to64(bytes), mode});
    // What was asked meanwhile was about what was there before.
    if (from?.inside) this.trusted?.clear();
    this.told(path, bytes, from, mode);
  }
  async drop(path, from) {
    if (from?.inside) await this.keep(path, from);
    await this.cosmic('remove', {path});
    this.mark(path, null); this.told(path, null, from);
    if (/(^|\/)\.git\/HEAD$/.test(path)) this.mark(path.slice(0, -5), null);
  }
  told(path, bytes, from, mode) {
    // Without `at`, `home` reads it again.
    const file = bytes && {bytes, mode};
    if (from && file && !this.files.has(path)) from.made?.add(path);
    if (file) this.files.set(path, file); else this.files.delete(path);
    for (const late of this.homes) late.set(path, file);
    // All of one step is told in one: a program that hears of a part takes the rest for a change of its own.
    if (this.going) return void this.going.set(path, [bytes, mode, from]);
    for (const program of this.live) if (program !== from) program.tell([[path, bytes, mode]]);
    this.changed?.(path, from);
  }
  /** Does `work`, then tells what changed meanwhile. */
  async together(work) {
    const going = this.going = new Map();
    try { await work(); } finally {
      this.going = null;
      for (const program of this.live) { const its = [...going].filter(([, [, , by]]) => by !== program).map(([path, [bytes, mode]]) => [path, bytes, mode]); if (its.length) program.tell(its); }
      for (const [path, [, , by]] of going) this.changed?.(path, by);
    }
  }
  /** The bytes of `path`, or null where there is no such file. */
  async bytes(path) { return (await this.held(path))?.bytes ?? null; }
  /** The bytes of `path` and its mode, or null. */
  async held(path) {
    try { const {body, mode = 0o644} = await this.cosmic('read', {path}); return {bytes: from64(body), mode}; } catch (error) {
      if ((await this.cosmic('files')).files.some(file => file.path === path)) throw error;
      return null;
    }
  }
  /** Whether `path` is a copy of a file of the person's: it has its `bytes`, and was not an agent's before. */
  owned(path, bytes) {
    if (this.suspect(path)) return false;
    const of = sum(bytes);
    for (const [name, file] of this.files) if (name !== path && !name.startsWith('.old/') && file.bytes.length === bytes.length && !this.marks.has(name) && (file.sum ??= sum(file.bytes)) === of && file.bytes.every((byte, i) => byte === bytes[i])) return true;
    return false;
  }
  /** Whether what is in `path` may be an agent's. Of what git keeps for itself, its repository says it (`holds`). */
  suspect(path) { return /^(agent|drawn|doubt)$/.test(this.marks.get(path)) && base_of(path) === null; }
  /** Whether what is in `path` is an agent's, and nothing of the person's. */
  agents(path) { return /^(agent|drawn)$/.test(this.marks.get(path)); }
  /** Keeps what the person has in `path` before `from`, of an agent, changes it. An older version of theirs moves on. */
  async keep(path, from) {
    if (this.agents(path) || (from.here && !from.here.has(path)) || path.endsWith('/') || (/(^|\/)\.git\//.test(path) && !REFS.test(path))) return;
    const now = await this.held(path);
    if (!now) return;
    // To look for a file that is not there lists all, which many files would feel.
    const there = name => !from.here || from.here.has(name) ? this.held(name) : null;
    const old = before(path), older = this.agents(old) ? null : await there(old);
    // What may be an agent's puts no last version away that is the person's.
    const last = version(path, VERSIONS), most = older && this.suspect(path) && !this.suspect(last) && await there(last) && (this.suspect(version(path, VERSIONS - 1)) || !await there(version(path, VERSIONS - 1))) ? VERSIONS - 1 : VERSIONS;
    if (older && !REFS.test(path)) for (let i = most, held = null; i > 0; i--) {
      held = i > 1 ? await there(version(path, i - 1)) : older;
      if (!held) continue;
      const from = i > 1 ? version(path, i - 1) : old;
      await this.cosmic('write', {path: version(path, i), body: to64(held.bytes), mode: held.mode}); this.mark(version(path, i), this.marks.get(from) ?? null); this.told(version(path, i), held.bytes, undefined, held.mode);
    }
    await this.cosmic('write', {path: old, body: to64(now.bytes), mode: now.mode});
    this.mark(old, this.marks.get(path) === 'doubt' ? 'doubt' : null); this.told(old, now.bytes, undefined, now.mode);
    if (!REFS.test(path)) from.theirs?.add(path);
  }
  /** Writes `path` as a page that an agent drew: whether that changed a file of the person's. */
  async drawn(path, bytes) {
    const from = {inside: true, theirs: new Set()};
    await this.next(async () => { await this.put(path, bytes, from); this.mark(path, 'drawn'); });
    return from.theirs.size > 0;
  }
  /** Gives `path` and the version from before each other's place: whether `path` is now what an agent wrote. */
  undo(path) {
    return this.next(async () => {
      const old = before(path), was = await this.held(old), now = await this.held(path), marks = [this.marks.get(old), this.marks.get(path)];
      if (!was) throw new Error(`there is no version of ${path} from before`);
      // The agent had removed it.
      if (marks[0] === 'gone') {
        if (now) await this.cosmic('write', {path: old, body: to64(now.bytes), mode: now.mode});
        await this.cosmic('remove', {path}); this.mark(old, null); this.mark(path, null); this.told(path, null);
        return true;
      }
      if (!now) this.mark(old, 'gone');
      await this.cosmic('write', {path, body: to64(was.bytes), mode: was.mode}); this.mark(path, marks[0]);
      if (now) { await this.cosmic('write', {path: old, body: to64(now.bytes), mode: now.mode}); this.mark(old, marks[1]); this.told(old, now.bytes, undefined, now.mode); }
      this.told(path, was.bytes, undefined, was.mode); this.trusted?.clear();
      return this.agents(path);
    });
  }
  /** Notes who wrote `path`: an `agent`, one that has `drawn` it, a program in `doubt`, or the person, who has no
   *  mark, or `mine` where their page may do what an agent's does. The
   *  version from before of one that is `gone` says that an agent had removed it. */
  mark(path, who) {
    if ((this.marks.get(path) ?? null) === who || path.endsWith('/')) return;
    if (who) this.marks.set(path, who); else this.marks.delete(path);
    // An answer about what may run holds until an agent writes something else (`put`), or has it back here.
    if (this.agents(path) && runs(path)) this.trusted?.clear();
    if (this.known) this.marking ??= setTimeout(() => this.store(), 200);
  }
  /** Keeps the marks for the next time the page is loaded: whether it could. */
  store() {
    clearTimeout(this.marking); this.marking = null;
    if (!this.known) return Promise.resolve(true);
    const all = [...this.marks].filter(([path]) => !/\.git\/objects\//.test(path));
    // Where there is no room for them, a file is kept all the same, and they are tried again with the next.
    return this.cosmic('secret', {name: 'touched', value: JSON.stringify(Object.fromEntries(all.length > MARKS_MOST ? all.filter(([path]) => runs(path)).slice(-MARKS_MOST) : all))}).then(() => true, () => false);
  }
  async marked() {
    try { for (const [path, who] of Object.entries(JSON.parse((await this.cosmic('secret', {name: 'touched'})).value || '{}'))) if (!this.marks.has(path)) this.marks.set(path, who); } catch {}
    // Older marks do not say which repositories hold an agent's work.
    for (const [path, who] of [...this.marks]) if (who === 'agent' && base_of(path) !== null) this.marks.set(base_of(path) + '.git', 'holds');
    this.known = true;
  }
  /** The files of `put`, of a program of the person's, that are in doubt, each with whether it holds the bytes of an agent's file: what holds the bytes of an agent's file is one, moved
   *  or copied, and so is what `git` takes out of a repository that holds an agent's work. Such a repository is marked, as
   *  `r/.git`, and so is one that another program than `git` puts there meanwhile, which may be the same one moved. */
  async likes(put, from) {
    const likes = new Map(), others = this.others(), sized = new Map(), git = from.words?.[0] === 'git', bases = new Set(), all = new Set();
    for (const [path] of put) { const base = base_of(path); if (base !== null && (git || /\.git\/(HEAD$|objects\/)/.test(path))) bases.add(base); }
    for (const path of [...this.files.keys(), ...put.map(([path]) => path)]) { const base = base_of(path); if (base !== null) all.add(base); }
    // A file is of the nearest repository above it.
    const of = path => [...all].filter(base => path.startsWith(base)).sort((a, b) => b.length - a.length)[0], holds = base => this.marks.get(base + '.git') === 'holds';
    const some = [...this.marks.values()].includes('holds');
    for (const base of bases) if (git ? others.some(path => of(path) === base) : some) this.mark(base + '.git', 'holds');
    if (git) for (const [path] of put) if (base_of(path) === null && holds(of(path))) likes.set(path, false);
    if (!others.length) return likes;
    for (const [path, bytes] of put) if (bytes.length) sized.set(bytes.length, [...(sized.get(bytes.length) ?? []), [path, bytes, sum(bytes)]]);
    const {files} = await this.cosmic('files'), there = new Map(files.map(file => [file.path, file]));
    for (const path of others) {
      const file = there.get(path), same = sized.get(file?.size), was = this.files.get(path);
      if (!same) continue;
      const bytes = was?.at === file.at && was.bytes.length === file.size ? was.bytes : await this.bytes(path), of = bytes && sum(bytes);
      if (bytes) for (const [name, body, its] of same) if (its === of && !likes.get(name) && body.every((byte, i) => byte === bytes[i])) likes.set(name, name === path);
    }
    return likes;
  }
  save(put, gone, say, from, away) {
    // What it wrote or moved to where no other program sees it is there still, and may come back.
    if (away && from.shell && !from.inside) {
      const left = from.now ?? gone.find(path => this.suspect(path));
      if (left || this.mixes(from)) from.beyond = from.stays = true;
      if (left) this.reads(from, left);
    }
    // As it is now: the shell's next line may be another's.
    const mixed = !from.inside && this.mixes(from), git = from.words?.[0] === 'git', read = from.now || from.beyond;
    return this.next(async () => {
      let whole = true;
      const likes = from.inside ? new Map() : await this.likes(put, from);
      if (from.inside) from.here = new Set((await this.cosmic('files')).files.map(({path}) => path));
      else if (!mixed) {
        // What `git` puts there is another file. Another program, as `fix` or a shell's `sed -i`, may have changed the agent's own.
        // One that it takes away meanwhile may be what it puts elsewhere.
        // And what is new may be made of the agent's file that it read, as an archive is and what comes out of one.
        const leaf = path => path.split('/').at(-1), moved = gone.filter(path => this.suspect(path)), some = moved.some(runs), leaves = new Set(moved.map(leaf));
        // A list of files says what an agent named them.
        const named = this.others().map(leaf).filter(odd), lists = bytes => { if (!named.length || bytes.length > 1 << 20) return false; const text = new TextDecoder().decode(bytes); return named.some(name => text.includes(name)); };
        if (!git) for (const [path, bytes] of put) if (!likes.has(path) && (lists(bytes) || some || leaves.has(leaf(path)) || this.suspect(path) || (read && (from.shell || RUNNERS.has(from.words[0]) || from.made.has(path) || !this.files.has(path)) && !this.owned(path, bytes)))) likes.set(path, false);
        const marked = put.filter(([path]) => this.marks.has(path) && !likes.has(path));
        for (const [path] of marked) this.mark(path, null);
        if (marked.length) await this.store();
      }
      await this.together(async () => {
        for (const [path, bytes, mode] of put) await this.put(path, bytes, from, likes.get(path) && this.agents(path) ? 'same' : (mixed && !this.owned(path, bytes)) || likes.has(path), mode).then(() => from.lost.delete(path), error => { whole = false; from.lost.add(path); say(`${path} was not kept: ${error.message}\n`); });
        // A file moved to a name that is refused stays where it was.
        for (const path of gone) from.lost.delete(path);
        if (whole) for (const path of gone) await this.drop(path, from).catch(error => { if (path.endsWith('/')) return; from.lost.add(path); say(`${path} was not removed: ${error.message}\n`); });
      });
    });
  }

  /** Whether to give `name`, of a repository, the content `bytes`, or none, takes away what the person has there: an object
   *  never changes, and a log only grows. */
  async takes(name, bytes, here) {
    if (!HELD.test(name) || !here.has(name) || this.agents(name)) return false;
    if (!bytes) return true;
    const was = await this.bytes(name) ?? new Uint8Array(), grown = bytes.length >= was.length && was.every((byte, i) => byte === bytes[i]);
    return /(^|\/)logs\//.test(name) ? !grown : !(grown && bytes.length === was.length);
  }
  /** Keeps what a program of an agent changed: the files freely, as what the person had stays. A git repository that holds a
   *  file of the person's is one thing, `NAME/.git`: what says where it pushes and what runs in it is asked for, and
   *  what would take its commits away. */
  async theirs(put, gone, say, from) {
    const names = [...put.map(([name]) => name), ...gone], not = new Set(names.filter(kept_from_agents)), told = [...not].filter(name => !name.startsWith('.cache/'));
    if (told.length) say(`not kept, as an agent's programs change no name that begins with a dot: ${told.slice(0, 5).join(' ')}\n`);
    const list = async () => { await this.saving; return new Map((await this.cosmic('files')).files.map(({path, at, size}) => [path, `${at} ${size}`])); };
    let here = await list();
    const others = new Map(), refuse = (which, why) => {
      if (which.length) say(`not kept, as ${why}: ${which.slice(0, 5).join(' ')}\n`);
      for (const name of which) { not.add(name); from.lost.add(name); }
      return which;
    };
    for (const name of names) if (!not.has(name)) {
      const [, base] = /^(.*?\/)\.git(\/|$)/.exec(name) ?? [], of = (base, file) => file.startsWith(base) && !this.agents(file) && !/\.git\/objects\//.test(file);
      if (base) { if ((!WORKS.test(name) || await this.takes(name, put.find(([one]) => one === name)?.[1], here)) && [...here.keys()].some(file => of(base, file))) others.set(name, base + '.git'); continue; }
      // One with no files beside it is its own folder.
      const [, bare] = /^(.*\/)(?:config|commondir|hooks\/.*|info\/.*|objects\/info\/alternates|objects\/.*|logs\/.*)$/.exec(name) ?? [];
      if (bare && /\/(objects\/(?!info\/alternates)|logs\/)/.test('/' + name) && !await this.takes(name, put.find(([one]) => one === name)?.[1], here)) continue;
      if (bare && [...here.keys()].some(file => file.startsWith(bare) && /^(HEAD$|objects\/([0-9a-f]{2}\/[0-9a-f]{38}|pack\/pack-))/.test(file.slice(bare.length))) && [...here.keys()].some(file => file.startsWith(bare) && !this.agents(file))) others.set(name, bare.slice(0, -1));
    }
    if (others.size) {
      const things = [...new Set(others.values())], kept = new Set(from.agent ? await from.agent.kept(things) : things), now = await list();
      const refused = refuse([...others.keys()].filter(name => kept.has(others.get(name))), 'the person did not let the agent change them');
      // Nor is what the person wrote or removed while they were asked.
      refused.push(...refuse(names.filter(name => !not.has(name) && here.get(name) !== now.get(name)), 'they changed meanwhile'));
      // A folder that they would have left empty is not, so it is not told as one that is.
      for (const [name] of put) if (name.endsWith('/') && refused.some(file => file !== name && file.startsWith(name))) { not.add(name); refused.push(name); }
      here = now;
      from.tell(await Promise.all(refused.map(async name => [name, here.has(name) ? await this.cosmic('read', {path: name}).then(({body}) => from64(body), () => null) : null])));
    }
    from.theirs.clear();
    await this.save(put.filter(([name]) => !not.has(name)), gone.filter(name => !not.has(name)), say, from);
    const theirs = [...from.theirs];
    if (theirs.length) { say(`what the person had stays in ${theirs.slice(0, 5).map(before).join(' ')}${theirs.length > 5 ? ` and ${theirs.length - 5} more` : ''}\n`); from.agent?.changed(theirs); }
  }

  /** What was compiled of cosmic's own tree, or null where the page has none: without it `cosmic test` there takes minutes.
   *  Each program gets it as it was published. What one adds goes to no other, as it is code that the next would run. */
  builds() {
    const whole = async () => {
      const parts = [], signal = AbortSignal.timeout(BUILDS_MOST_MS);
      // desktop/publish.sh cuts it: each part but the last is full. All of them, or nothing.
      do {
        const got = await fetch(new URL('builds.db.' + 'abcdefgh'[parts.length], import.meta.url), {signal});
        if (!got.ok) return null;
        parts.push(await got.blob());
      } while (parts.at(-1).size === BUILDS_PART);
      return new Blob(parts);
    };
    return this.compiled ??= whole().catch(() => { this.compiled = null; return null; });
  }

  /** Starts `cosmic` with `words`. `out(bytes, fd)` takes what it prints.
   *  `serve(kind, rest, to, on)` answers the streams that only a terminal's shell opens, and says whether it did.
   *  `agent` is the agent (agent.js) whose program it is: the agent itself, or, with `inside`, one that the agent started.
   *  One that a program starts by itself has no `agent`, and is `guarded`, as what it starts is: no one is asked for it.
   *  `typed`: the shell of a terminal starts it, for the person.
   *  `mixed`: it may do what an agent wrote, as what started it did; 'now', also once the agent's files are gone.
   *  `noted(path)` is told of a file that may be an agent's and that it read, as what started it may get its words.
   *  `terminal`: its input is what is typed, which a program reads a line at a time.
   *  `draws`: the columns and rows of the terminal that shows what it prints, which draws pictures. */
  start(words, {out, serve, env: own = {}, agent = null, inside = false, guarded = false, typed = false, mixed = false, noted, draws, terminal = false}) {
    const worker = new Worker(new URL('program.js', import.meta.url), {type: 'module'}), waiting = [], closers = new Map();
    let finish, live = false, over = false;
    const missed = [], git = typed && !agent && !inside && words[0] === 'git';
    // `read`: a file that may be an agent's and that it opened, or null, and `now` one of its present line, where it is a shell
    // (shell.js). `does`: what it starts is to know.
    const program = {git, noted, made: new Set(), read: null, now: null, stays: false, does: () => program.mixed || (program.read ? 'now' : false), lost: new Set(), theirs: new Set(),
      words, shell: !!serve, typed, mixed: mixed || (!serve && RUNNERS.has(words[0]) && this.others().some(runs)) || words.some(word => /\.(tl|lua|sh)$/.test(word) || this.marks.has(word.replace(/^(\.?\/)+/, '').replace(/^home\/tab\//, ''))), agent, inside, guarded: guarded || !!agent || (words.find((word, i) => !word.startsWith('-') && words[i - 1] !== '--database') === 'agent'), tell: changes => { if (inside) changes = changes.filter(([name]) => !kept_from_agents(name)); if (live) worker.postMessage({changes}); else missed.push(changes); },
      done: new Promise(done => { finish = done; }),
      input: bytes => program.give({input: bytes}), give: message => { if (live) worker.postMessage(message); else waiting.push(message); },
      // Ctrl-D: what is read ends once, for whichever program reads.
      mark: () => program.give({mark: true}),
      end: () => program.input(new Uint8Array()),
      kill: (status = 130) => {
        if (over) return;
        over = true; this.live.delete(program);
        worker.terminate(); this.command.stop(worker);
        for (const close of closers.values()) close();
        children.stop();
        finish(status);
      },
    };
    // What it starts by itself, as an agent does its worker: held as it is.
    const children = new Runs(({argv: [, ...list]}, run) => {
      const child = this.start(list, {agent, inside: program.guarded, guarded: program.guarded, mixed: program.does(), noted: path => this.reads(program, path), env: own, out: (bytes, fd) => run.said(fd === 2 ? 'err' : 'out', {bytes})});
      run.begun(child);
      return child.done;
    });
    if (this.mixes(program)) program.mixed = 'now';
    program.shows = words[0] === 'git' && this.shows(words.slice(1), own.PWD ?? '');
    this.live.add(program);
    const say = text => out(encoder.encode(text), 2);
    const writers = new Map();
    worker.onerror = event => { say(`the program did not start: ${event.message ?? 'no worker'}\n`); program.took = 0; program.kill(134); };
    // What an agent's program does after it changed a file waits until the file is kept, or refused.
    let turn = Promise.resolve();
    worker.onmessage = ({data}) => {
      if (!inside) return void heard(data);
      turn = turn.then(() => data.put ? this.theirs(data.put, data.gone, say, program) : heard(data)).catch(error => say(error.message + '\n'));
    };
    const heard = data => {
      if (over) return;
      // What an agent says, and what git shows of files, may be an agent's words: whoever started them has read those.
      if (data.out && !inside) { if (program.guarded) noted?.('what an agent said'); else if (program.shows) noted?.('what git showed'); }
      if (data.out) return void out(data.out, data.fd);
      if (data.opened) {
        const read = data.opened.find(path => this.suspect(path));
        if (read) this.reads(program, read);
        return;
      }
      if (data.put) return void this.save(data.put, data.gone, say, program, data.away);
      // A program whose file was refused did not do what it says it did.
      if ('exit' in data) return void this.saving.then(() => { program.took = data.read; program.kill(data.exit || (program.lost.size ? 5 : 0)); });
      if (data.write) return void writers.get(data.write)?.(data.bytes);
      if (data.close) { closers.get(data.close)?.(); closers.delete(data.close); writers.delete(data.close); return; }
      const id = data.open, to = message => { if (!over) worker.postMessage({stream: id, ...message}); };
      const fail = why => to({why}), url = String(data.url), [kind] = url.split(':', 1), rest = url.slice(kind.length + 1);
      const on = (write, close) => { writers.set(id, write); closers.set(id, close); };
      if (serve?.(kind, rest, to, on) || children.serve(kind, rest, to, on)) return;
      if (['tcp', 'tls', 'ws', 'wss'].includes(kind)) this.connect(kind, rest, program, to, on, data).catch(error => fail(error.message));
      else if (kind === 'unix' && rest === DESKTOP && (agent || !program.guarded)) {
        // A program of the person's does there what an agent may.
        if (!agent && !program.hand) { const hand = program.hand = this.hand(); hand.from = `a program, “cosmic ${words.join(' ').slice(0, 100)}”`; hand.allow = () => this.wary(program, 'write to an agent, which costs money', hand.over.signal); program.done.then(() => hand.end()); }
        this.desktop(agent ?? program.hand, to, on);
      }
      else if (kind === 'unix' && rest === TAILSCALED) this.tailscaled(program.guarded, to, on);
      else fail(kind === 'unix' ? 'this tab has no such service' : 'nothing answers here');
    };
    Promise.all([this.home(), this.cosmic('env', {git}), this.command.ready()]).then(async ([files, {env: held}]) => {
      if (over) return;
      const env = {TERM: 'dumb', HOME: '/root', PWD: '/home/tab', TMPDIR: '/tmp', PATH: '/bin', LANG: 'C.UTF-8', TZ: Intl.DateTimeFormat().resolvedOptions().timeZone ?? 'UTC', COSMIC_BUILD_CACHE: '0', COSMIC_BUILD_HOME: '/tmp/cosmic', ...held, ...own, ...(draws ? {TERM_PROGRAM: 'cosmic', COLUMNS: String(draws.columns), LINES: String(draws.rows)} : {})};
      // The shell hands on what it was started with, so this comes last.
      if (/^(build|check|fix|test)$/.test(words[0]) && cosmics(env.PWD, files)) env.COSMIC_BUILD_CACHE = BUILDS;
      const given = {}, mine = words.some(word => /^--mcp(=|$)/.test(word));
      if (agent && !inside && mine) say('the servers are those of --mcp alone, so the agent does not see the desktop\n');
      if (agent && !inside && !mine) {
        const config = (env.XDG_CONFIG_HOME || env.HOME + '/.config') + '/cosmic/mcp.json', name = config.startsWith(HERE) ? config.slice(HERE.length) : config.startsWith(HOME) ? '.root/' + config.slice(HOME.length) : '';
        const found = files.find(([path]) => path === name);
        let own = {};
        if (found) try { own = JSON.parse(decoder.decode(found[1])); if (own?.constructor !== Object) throw new Error('it is no object'); } catch (error) { say(`${config} is left out: ${error.message}\n`); }
        given[SERVERS] = encoder.encode(JSON.stringify({...own, servers: {...own.servers, desktop: {socket: DESKTOP, description: await agent.about(files.map(([path]) => path), words.some(word => /^(resume|--(continue|session|fork)(=.*)?)$/.test(word)))}}}));
        words = [...words.slice(0, 2), '--mcp', SERVERS, ...words.slice(2)];
      }
      if (env.COSMIC_BUILD_CACHE === BUILDS) {
        const builds = await this.builds();
        if (builds) given[BUILDS] = new Uint8Array(await builds.arrayBuffer());
      }
      // What an agent starts asks no model.
      if (inside) for (const name of Object.keys(MODELS)) delete env[name];
      await this.command.start(worker, {args: ['cosmic', ...words], env, files: inside ? files.filter(([name]) => !kept_from_agents(name)) : files, given, terminal});
      if (over) return this.command.stop(worker);
      live = true;
      for (const changes of missed) worker.postMessage({changes});
      for (const message of waiting) worker.postMessage(message);
    }).catch(error => { say(`cosmic did not start: ${error.message}\n`); program.kill(134); });
    return program;
  }

  /** Which way leads to `host`, a plain one: 'node' or 'browser'. The tab's own program knows (cmd/cosmic/tabos/ways.tl). */
  async route(host, agent = false, git = false) { return (await this.cosmic('way', {host, agent, git})).way; }
  /** The desktop, for `agent`: a message of MCP a line, each way. */
  desktop(agent, to, on) {
    const text = new TextDecoder();
    let left = '', open = true;
    on(bytes => {
      const lines = (left + text.decode(bytes, {stream: true})).split('\n');
      left = lines.pop();
      for (const line of lines) if (line.trim()) (agent.over.signal.aborted ? Promise.reject(new Error('the agent has ended')) : this.saving.then(() => this.cosmic('desktop', {agent: agent.id, line}))).then(got => { if (open && got.line) to({bytes: encoder.encode(got.line + '\n')}); }, error => { if (open) to({why: error.message}); });
    }, () => { open = false; });
    to({opened: true});
  }

  /** Whether git, with `words` and in the folder `at`, shows what may be an agent's: a file or a commit of that repository. */
  shows(words, at) {
    let i = 0;
    while (words[i]?.startsWith('-')) i += /^-[Cc]$/.test(words[i]) ? 2 : 1;
    if (!SHOWS.has(words[i])) return false;
    let root = (at + '/').startsWith(HERE) ? (at + '/').slice(HERE.length) : '';
    // Another folder may be named: then any repository's will do.
    if (i > 0) root = ''; else while (root && ![...this.files.keys()].some(path => path.startsWith(root + '.git/'))) root = root.replace(/[^/]*\/$/, '');
    return [...this.marks].some(([path, who]) => path.startsWith(root) && !path.startsWith('.old/') && (who === 'holds' || this.suspect(path)));
  }
  /** Notes that `program`, or one that it started, read `path`, which may be an agent's. `git` runs nothing that it reads. */
  reads(program, path) {
    if (program.guarded || program.words[0] === 'git') return;
    program.read ??= path; program.now ??= path;
    program.noted?.(path);
  }
  /** Whether `program`, of the person's, may do what an agent wrote. */
  mixes({mixed, guarded}) { return !guarded && (mixed === 'now' || (!!mixed && this.others().length > 0)); }
  /** The files that a program may have from an agent. */
  others() { return [...this.marks].filter(([path, who]) => !/^(gone|mine|holds)$/.test(who) && !path.startsWith('.old/') && !/(^|\/)\.git\//.test(path)).map(([path]) => path); }
  /** Whether `line`, for a shell, may run a file of an agent's: it names one, or one that it does not name is a program and
   *  the line runs a script or says its words in another way. */
  names(line) {
    const all = this.others(), words = new Set(line.split(/[^\w.\-]+/)), script = /(^|[\r;&|({!]|(^|\s)(if|then|elif|else|do|while|until|time|command))\s*\.\s|(^|[\s;&|(])(sh|source|eval|exec|cosmic\s+(sh|run|test|build|repl|-e))\s|\.\//.test(line);
    // A name with such signs is run where the line gives it to a shell, or says it as a command.
    const says = /(^|[;&|({!)\r\n`]|(^|\s)(do|then|else|elif|if|while|until|time|command|env|nohup))[ \t]*(?:\w+=[^\s;&|]*[ \t]+)*(["']?\$|\.\s|`)/.exec(line)?.[4];
    if (all.some(odd) && (/[$`]$/.test(says ?? '') || /(^|[\s;&|(])eval(?![\w-])/.test(line)
      || ((says || /(^|[\s;&|(\/])(sh|source|xargs)(?![\w./-])/.test(line)) && /[*?]|(^|[\s;&|(`])(ls|find|for|git|tar|unzip)(?![\w-])/.test(line)))) return true;
    return all.some(path => { const leaf = path.split('/').at(-1); return words.has(leaf) || (/[^\w.\-]/.test(leaf) && line.includes(leaf)); })
      || (script && all.length > 0 && /[*?[$`\\]/.test(line)) || (all.some(runs) && (script || /[*?[$`\\]|\.(sh|tl|lua)\b/.test(line)));
  }
  /** Fails where `program` may do what an agent wrote and the person does not say yes to `what`, for which they are asked
   *  once until an agent writes something else. */
  async wary(program, what, signal) {
    if (!this.mixes(program) && !program.read) return;
    const said = this.trusted ??= new Map(), {shell, words} = program;
    if (!said.has(what)) {
      const some = program.read ? [program.read] : this.others().filter(path => this.agents(path)).sort((a, b) => runs(b) - runs(a)).slice(0, 3);
      const asked = this.asks(`Let ${shell || !words ? 'the shell' : `“cosmic ${words.join(' ').slice(0, 200)}”`} ${what}?`, `It may run what an agent wrote or changed${some.length ? ': ' + some.join(', ') : ''}.${program.stays ? ' A line before this one left that in the shell: `exit` begins a new one.' : ''}`, {signal});
      said.set(what, asked);
      if (await asked !== true && said.get(what) === asked) said.delete(what);
      if (await asked !== true) throw new Error('not done: an agent changed what this may run, and you did not say yes');
    } else if (await said.get(what) !== true) throw new Error('not done: an agent changed what this may run, and you did not say yes');
  }

  /** Opens a program's connection. One that is `held` to it, by a policy of its own, is led to no other host, and to a machine
   *  of the tailnet only where it is `named`. A WebSocket is always the browser's. An agent has the models alone, and what it started has nothing, until the person says
   *  yes to a host: a machine of the tailnet would take it for the person, and any other could be told what it read. */
  async connect(kind, rest, program, to, on, {held = false, named = true} = {}) {
    const early = [], {agent, inside} = program, gone = new AbortController();
    let write = bytes => early.push(bytes), close = () => { close = null; gone.abort(); };
    on(bytes => write(bytes), () => close?.());
    const socket = kind === 'ws' || kind === 'wss' ? new URL(`${kind}:${rest}`) : null, tls = kind === 'tls' || kind === 'wss';
    const at = socket ? `${socket.hostname}:${socket.port || (tls ? 443 : 80)}` : rest, cut = at.lastIndexOf(':'), host = plain(at.slice(0, cut)), port = Number(at.slice(cut + 1));
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('not a port: ' + rest);
    if (kind === 'ws' && !/^(127\.0\.0\.1|localhost)$/.test(host)) throw new Error(`${host}: the browser opens a WebSocket that is not encrypted to this computer alone: use wss`);
    // Asked before the name is looked up, which may tell the name to others.
    if (program.guarded && !(kind === 'tls' && !inside && port === 443 && models(host))) {
      if (!agent) throw new Error('an agent that a program starts reaches the models alone; one that you start in a terminal can ask you for more');
      await agent.reach(host, port, tls, gone.signal);
    }
    if (!program.guarded) await this.wary(program, `connect to ${place(host, port)}${tls ? '' : ', maybe not encrypted'}`, gone.signal);
    const way = await this.route(host, program.guarded, program.git);
    if (close === null) return;
    // An exit node's way is refused with that of a machine, as they are one here.
    if (!named && !(tls && way === 'browser')) throw new Error(`${host}: a grant of every host gives none that this tab's network reaches: name it in the grant`);
    const then = (writes, closes) => { write = writes; close = closes; };
    if (socket) {
      const stream = {open: false, opened: () => { stream.open = true; to({opened: true}); }, push: bytes => to({bytes}), end: () => to({end: true}), fail: why => to({why})};
      const {webSocket} = await import('./host.mjs');
      if (close === null) return;
      const made = webSocket(socket.href, stream);
      then(bytes => {
        made.write(bytes);
        if (made.unsent() > REQUEST_MOST) { made.close(); stream.fail(`more than ${REQUEST_MOST >> 20} MB wait to be sent`); }
      }, made.close);
    } else if (tls && way === 'browser') this.browser({host, port, agent: program.guarded || held, git: program.git}, to, then); else this.tcp({host, port, agent: program.guarded, git: program.git}, to, then, tls);
    for (const bytes of early.splice(0)) write(bytes);
  }

  /** One request to the tab's node, as tailscaled takes it at its socket, and the answer. */
  tailscaled(agent, to, on) {
    const text = new TextDecoder();
    let request = '';
    on(bytes => {
      if (request === null) return;
      request += text.decode(bytes, {stream: true});
      if (!request.includes('\r\n\r\n')) return;
      this.cosmic('localapi', {request, agent}).then(({reply}) => { to({bytes: encoder.encode(reply)}); to({end: true}); }, error => to({why: error.message}));
      request = null;
    }, () => {});
    to({opened: true});
  }

  /** A connection by the tab's node, to a machine of the tailnet, or through the WireGuard tunnel or the exit node, which speaks TLS there where `tls` is set. */
  tcp(site, to, on, tls = false) {
    const early = [];
    let conn, closed = false, turn = Promise.resolve();
    const send = bytes => { for (let at = 0; at < bytes.length; at += SEND_MOST) piece(bytes.subarray(at, at + SEND_MOST)); };
    const piece = bytes => { turn = turn.then(() => this.cosmic('send', {conn, body: to64(bytes)})).catch(error => to({why: error.message})); };
    on(bytes => conn === undefined ? early.push(bytes) : send(bytes), () => { closed = true; if (conn !== undefined) { this.conns.delete(conn); turn.finally(() => this.cosmic('send', {conn}).catch(() => {})); } });
    this.dialing++;
    this.cosmic('dial', {...site, tls}).then(got => {
      conn = got.conn;
      const held = this.early.filter(one => one.conn === conn);
      if (!--this.dialing) this.early = [];
      if (closed) return this.cosmic('send', {conn});
      const take = (bytes, why) => to(bytes ? {bytes} : why ? {why} : {end: true});
      this.conns.set(conn, take);
      to({opened: true});
      for (const one of held) this.conn(one);
      for (const bytes of early) send(bytes);
    }, error => { this.dialing = Math.max(0, this.dialing - 1); to({why: error.message}); });
  }

  /** An https request, in the words of HTTP/1.1, which the browser makes: one for each stream. */
  browser(site, to, on) {
    const stop = new AbortController();
    let held = [], size = 0, head = null, sent = false;
    const take = bytes => {
      if (sent) return;
      held.push(bytes); size += bytes.length;
      if (size > REQUEST_MOST) { sent = true; return to({why: 'a request of more than 32 MB'}); }
      if (!head) {
        const all = joined(held), end = decoder.decode(all.subarray(0, 65536)).indexOf('\r\n\r\n');
        if (end < 0) return;
        const [line, ...lines] = decoder.decode(all).slice(0, end).split('\r\n'), [method, path] = line.split(' ');
        const headers = lines.map(one => [one.slice(0, one.indexOf(':')).toLowerCase(), one.slice(one.indexOf(':') + 1).trim()]);
        head = {method, path, headers, chunked: headers.some(([name, value]) => name === 'transfer-encoding' && /chunked/i.test(value)),
          length: Number(headers.find(([name]) => name === 'content-length')?.[1] ?? 0)};
        const start = encoder.encode(decoder.decode(all).slice(0, end + 4)).length;
        held = [all.subarray(start)];
      }
      const all = joined(held), body = head.chunked ? unchunked(all) : all.length >= head.length ? all.subarray(0, head.length) : null;
      held = [all];
      if (!body) return;
      sent = true;
      this.fetched(site, head, body, to, stop.signal);
    };
    on(bytes => { try { take(bytes); } catch (error) { sent = true; to({why: error.message}); } }, () => stop.abort());
    to({opened: true});
  }
  async fetched({host, port, agent, git}, {method, path, headers}, body, to, signal) {
    try {
      // A path that does not begin as one would go on with the host's name.
      if (!path?.startsWith('/')) throw new Error('not a path: ' + path);
      const url = new URL(`https://${host.includes(':') ? `[${host}]` : host}:${port}${path}`), kept = new Headers();
      // The tab's own program puts a key in, where the program holds the word for one and may send it there.
      const {headers: sent, secret} = await this.cosmic('request', {origin: url.origin, path: url.pathname, method, git, headers: headers.filter(([name]) => !OWN_HEADERS.test(name))});
      for (const [name, value] of sent) kept.append(name, value);
      const answer = await fetch(url, {method, headers: kept, body: method === 'GET' || method === 'HEAD' ? undefined : body, signal,
        credentials: 'omit', referrerPolicy: 'no-referrer', redirect: secret || agent ? 'error' : 'follow'});
      let text = `HTTP/1.1 ${answer.status} ${answer.statusText || 'OK'}\r\nconnection: close\r\n`;
      for (const [name, value] of answer.headers) if (!/^(content-length|content-encoding|transfer-encoding|connection)$/.test(name)) text += `${name}: ${value}\r\n`;
      to({bytes: encoder.encode(text + '\r\n')});
      if (answer.body) for (let reader = answer.body.getReader(), part; !(part = await reader.read()).done;) to({bytes: part.value});
      to({end: true});
    } catch (error) {
      if (!signal.aborted) to({why: error instanceof TypeError ? `${host}: the browser did not reach it, or the site does not let other pages read it (CORS)${agent ? ', or it leads elsewhere' : ''}` : error.message});
    }
  }
}

/** How a person is told of `host` at `port`: as an address has it, where the port of https goes unsaid. */
export const place = (host, port) => (host.includes(':') ? `[${host}]` : host) + (port === 443 ? '' : `:${port}`);
/** `host` as the browser reads it, so that what is checked is what is reached: 0x64.0x65.1.2 is 100.101.1.2. */
export function plain(host) {
  host = host.replace(/^\[|\]$/g, '');
  if (!/^([\da-f:.]*:[\da-f:.]*|[\w.-]+)$/i.test(host)) throw new Error('not the name of a host: ' + host);
  const read = new URL(`https://${host.includes(':') ? `[${host}]` : host}`).hostname.replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (/^$|\.\.|\.$/.test(read)) throw new Error('not the name of a host: ' + host);
  const [, high, low] = /^::ffff:([\da-f]+):([\da-f]+)$/.exec(read) ?? [];
  return high ? [high, low].flatMap(part => [parseInt(part, 16) >> 8, parseInt(part, 16) & 255]).join('.') : read;
}

/** The body whose chunks `bytes` holds, or null while some are to come. */
function unchunked(bytes) {
  const parts = [];
  for (let at = 0; ;) {
    const end = bytes.indexOf(10, at);
    if (end < 0) return null;
    const [digits] = /^[0-9a-f]{1,8}(?=[;\s])/i.exec(decoder.decode(bytes.subarray(at, end + 1))) ?? [], size = parseInt(digits, 16);
    if (!digits) throw new Error('a chunk with no size');
    if (size === 0) return joined(parts);
    if (bytes.length < end + 1 + size + 2) return null;
    parts.push(bytes.subarray(end + 1, end + 1 + size));
    at = end + 1 + size + 2;
  }
}
