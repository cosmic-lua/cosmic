// The keys of a person that the programs of a page use and cannot read. `cosmic keys serve` keeps them in a database in the browser's private
// storage. It runs in a `Host` of its own, beside the host with the programs, so that they cannot reach its memory. A program writes `key:HOST`
// in place of the key for HOST, and the key takes its place as the request leaves for HOST:
//
//   const keys = await Keys.open('keys', {module, cosmic, key});   // the core and the program of cosmic, as `loadProgram` gives them
//   await keys.add('api.example.com', 'sk-...');
//   const host = new Host({schemes: {tls: fetching(keys.signed(fetch)), unix: keys.files()}});
//
// The program then sends `authorization: Bearer key:api.example.com`. What HOST answers goes to the program as it is, so a site that shows what
// it was sent shows it the key too. The programs have the files of the keys (`cosmic.factotum.srv`) at the other end of `files()`.
//
// A machine in the page can have the keys itself, with `--screen --keys FILE`. `Keys.of(host)` then asks that machine, and `derived` gives the key of FILE.

import {Disk} from './disk.mjs';
import {Host} from './host.mjs';
import {fetching} from './worker_http.mjs';

const encoder = new TextEncoder(), INFO = encoder.encode('cosmic keys 2');
/** The headers that a key signs by, as in internal/cosmic/relay_credential.tl. In another one a site might show it in its answer. */
const CARRIERS = ['authorization', 'x-api-key', 'x-goog-api-key'];
/** The port with the files of the keys (`Page.PORT` in cosmic/factotum/page.tl), and where the database is. */
const PORT = 1, AT = '/keys', FILE = `${AT}/disk.db`;

/** Returns the key of the database, which is its own, as the same 32 bytes may open another disk. */
export async function derived(key) {
  if (key.length !== 32) throw new Error('a key of keys has 32 bytes');
  const base = await crypto.subtle.importKey('raw', key, 'HKDF', false, ['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: INFO}, base, 256));
}

/** What the program of the keys refused. */
class Refused extends Error {}

export class Keys {
  /**
   * Opens the keys in the storage `name`, or makes them. One tab at a time has them: this waits `wait` milliseconds for another one. If `name` is
   * null, they are only in memory. `key` is 32 bytes, as of passkey.mjs, that encrypt them, or none for keys that are not encrypted. Nothing runs
   * before the first use, or while there are no keys.
   *
   * `services` names the hosts of a sign-in: `{host, drops, how}` has the headers that the host does not let a page send, and a sentence that tells
   * the person how to sign in. The browser follows its redirects, except as `signed` says. `reach` makes the requests of a sign-in, as `fetch` does. `fault` hears what goes wrong beside the requests.
   */
  static async open(name, {module, cosmic, key, wait = 0, services = [], reach = (url, how) => fetch(url, how), fault = console.error, args = ['cosmic', '--database', '/cosmic.db', 'keys', 'serve']}) {
    const keys = new Keys();
    Object.assign(keys, {module, cosmic, services, reach, fault, args, key: key ? await derived(key) : null, disk: null, list: [], running: null, host: null, ended: null, closed: false, last: 0, waits: new Map()});
    if (name !== null) keys.disk = await Disk.open(name, {wait});
    return keys;
  }
  /**
   * Returns the keys of the machine that runs in `host` with `--screen --keys`. Each line of its output that has `keys` must go to `heard`. Its client
   * starts and ends the machine, and then calls `close`. Its programs have the files of the keys in /dev/machine/keys, and not by `files()`. `services` and `fault` are as in `open`.
   */
  static of(host, {services = [], fault = console.error} = {}) {
    const keys = new Keys(), {promise, resolve, reject} = Promise.withResolvers();
    promise.catch(() => {});
    return Object.assign(keys, {services, fault, disk: null, list: [], running: promise, host, ended: null, closed: false, last: 0, waits: new Map(), within: reject, lists: () => resolve(host)});
  }
  /** Takes an event of the program of the keys (`Page.Event` in cosmic/factotum/page.tl). */
  heard({id, hosts, error, ...event}) {
    const wait = this.waits.get(id);
    if (hosts) { this.list = hosts; this.lists(); } else if (!wait) this.fault(error); else { this.waits.delete(id); if (error === undefined) wait.resolve(event); else wait.reject(new Refused(error)); }
  }
  /** Whether nothing was ever kept. It is false after `close`, because nobody can tell then. */
  get empty() { return !this.closed && !this.running && !this.disk?.list().length; }
  /** Returns the host of the keys when it answers. Starts it if it does not run. */
  starts() {
    if (this.closed) return Promise.reject(new Error('the keys are closed'));
    if (this.running) return this.running;
    const {promise, resolve, reject} = Promise.withResolvers(), decoder = new TextDecoder(), said = [];
    let rest = '';
    const host = new Host({args: [...this.args, ...this.key ? ['--encrypted'] : [], FILE], workers: globalThis.crossOriginIsolated ?? false, env: {PATH: '/bin', TERM: 'dumb', HOME: '/'}, files: {'/cosmic.db': this.cosmic}, schemes: {tls: fetching(this.reach)}, out: (fd, bytes) => {
      if (fd !== 1) return void said.push(bytes.slice());
      const lines = (rest + decoder.decode(bytes, {stream: true})).split('\n');
      rest = lines.pop();
      for (const line of lines) this.heard(JSON.parse(line));
    }});
    if (this.disk) host.mount(AT, this.disk);
    host.stdin.opened();
    if (this.key) host.stdin.push(this.key.slice());
    this.host = host; this.lists = () => resolve(host);
    this.ended = host.run(this.module).then(async code => code === 0 && this.closed ? null : new Error(`the program of the keys ended with status ${code}: ${await new Blob(said).text()}`), error => error).then(error => {
      const why = error ?? new Error('the keys are closed');
      this.running = this.host = null;
      reject(why);
      for (const wait of this.waits.values()) wait.reject(why);
      this.waits.clear();
      if (this.closed && error) throw error;
    });
    // Only `close` waits for it.
    this.ended.catch(() => {});
    return this.running = promise;
  }
  tells(what) { this.host?.stdin.push(encoder.encode(JSON.stringify(this.within ? {id: '', keys: what} : what) + '\n')); }
  /** Asks the program of the keys (`Page.Request` in cosmic/factotum/page.tl). `signal` ends a wait for a key. */
  async asks(what, signal) {
    await this.starts();
    if (this.closed) throw new Error('the keys are closed');
    signal?.throwIfAborted();
    const id = String(++this.last), {promise, ...wait} = Promise.withResolvers(), cancels = () => this.tells({id: '', cancel: id});
    this.waits.set(id, wait);
    this.tells({id, ...what});
    signal?.addEventListener('abort', cancels, {once: true});
    try { return await promise; } finally { signal?.removeEventListener('abort', cancels); }
  }
  /** The names of the hosts that have a key or a sign-in. `list` has what is known now: `host`, and `proto`, which is `oauth` for a sign-in. */
  async hosts() {
    if (!this.empty) await this.starts();
    return this.list.map(({host}) => host);
  }
  /** Adds `key` for `host`, a name with a port if that is not 443. That for Tailscale's control server is an auth key. It fails if the host has a key. */
  async add(host, key) { await this.asks({add: {host, key}}); }
  /** Deletes the key or the sign-in of `host`. No program can do this. */
  async delete(host) { await this.asks({delete: host}); }
  /** Returns the text that `keep` kept as `name`, or null: a secret of the page itself, such as the state of its tailnet node. No program sees it. */
  async state(name) { return this.empty ? null : (await this.asks({state: name})).value ?? null; }
  /** Keeps `value` as `name`, or with null deletes it. */
  async keep(name, value) { await this.asks({keep: {name, value: value ?? undefined}}); }
  /** Returns the auth key with which the page's node joins at the control server with the URL `server`, or null. No program sees it. */
  async authKey(server) { return this.empty ? null : (await this.asks({auth_key: server})).value ?? null; }
  /** Copies all to the new storage `name`, encrypted with `key`. */
  async copy(name, key) {
    const disk = await Disk.open(name), at = '/copy';
    try {
      if (disk.list().length) throw new Error(`the storage "${name}" is not new`);
      await this.starts();
      this.host.mount(at, disk);
      await this.asks({copy: {path: `${at}/disk.db`, key: btoa(String.fromCharCode(...await derived(key)))}});
    } finally { disk.close(); }
  }
  /** Ends the use of the keys, once all that was asked for is kept. A token for renewal works only once, so this waits for the next one. */
  async close() {
    this.closed = true;
    if (this.within) {
      const why = new Error('the keys are closed');
      this.within(why);
      for (const wait of this.waits.values()) wait.reject(why);
      return this.waits.clear();
    }
    try { this.host?.stdin.end(); await this.ended; } finally { this.disk?.close(); this.disk = null; }
  }
  /** Returns the handler of a scheme of a `Host` whose connections lead to the files of the keys, which speak 9P2000.L. */
  files() {
    return Object.assign((url, stream) => {
      let near = null, closed = false;
      const far = {get unread() { return stream.unread; }, push: bytes => stream.push(bytes), end: () => { if (!closed) stream.fail('the connection was cut'); }};
      this.starts().then(host => { if (closed) return; near = host.connect(PORT, far); stream.opened(); }).catch(error => stream.fail(error.message));
      return {write: bytes => near.write(bytes), unsent: () => near?.unsent() ?? 0, close: () => { closed = true; near?.close(); }, taken: () => near?.taken()};
    }, {direct: true});
  }
  /**
   * Returns `reach`, which makes a request as `fetch` does, with the key of the request's host in place of its name. If there is no key, it waits
   * while a program reads `needkey`. Otherwise the answer is the status 401 with the reason as `message` of a JSON object, and nothing is sent. `fetching` of worker_http.mjs follows no redirect of a request with a key. The browser follows
   * that of a service, such as to a repository with a new name, and takes `authorization` away if the host changes. The browser
   * removes no other header. So if a request names a key in another header, `signed` does not let the browser follow its redirect.
   * Nor does it for a program that is `held` to some hosts.
   */
  signed(reach) {
    return async (url, how) => {
      // `fetch` sends `post` as POST.
      const method = (how.method ?? 'GET').toUpperCase();
      const {host} = new URL(url), service = this.services.find(it => it.host === host), headers = new Headers(how.headers);
      for (const drop of service?.drops ?? []) headers.delete(drop);
      const has = CARRIERS.filter(name => /key:|^basic /i.test(headers.get(name)));
      if (has.length) {
        let given;
        try { ({headers: given} = await this.asks({sign: {host, method, headers: Object.fromEntries(has.map(name => [name, headers.get(name)]))}}, how.signal)); } catch (error) {
          if (!(error instanceof Refused)) throw error;
          // A connection that fails has no words for the program.
          return Response.json({message: error.message + (service?.how ? `. ${service.how}` : '')}, {status: 401});
        }
        for (const name of has) if (given[name] === undefined) headers.delete(name); else headers.set(name, given[name]);
      }
      return reach(url, {...how, headers, ...service && !how.held && has.every(name => name === 'authorization') && {redirect: 'follow'}});
    };
  }
}
