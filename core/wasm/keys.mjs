// Keys of a person that the programs of a page use and cannot read. The page keeps them outside of the host, in the browser's private storage. A program
// writes `key:HOST` in place of the key for HOST, and the key takes its place as the request leaves for HOST:
//
//   const keys = await Keys.open('keys.json', {key});   // `key` is 32 bytes, as of passkey.mjs, or none for a file that is not encrypted
//   await keys.keep('api.example.com', 'sk-...');
//   const signer = new Signer({keys, module, cosmic});          // the core and the program of cosmic, which puts the keys in
//   const host = new Host({schemes: {tls: fetching(signer.signed(fetch))}});
//
// The program then sends `authorization: Bearer key:api.example.com`. What HOST answers goes to the program as it is, so a site that shows what
// it was sent shows it the key too.

import {Host} from './host.mjs';
import {fetching} from './worker_http.mjs';

const encoder = new TextEncoder(), decoder = new TextDecoder(), MARK = encoder.encode('cosmic keys 1\n'), IV = 12;
/** The headers that a key signs by, as in internal/cosmic/relay_credential.tl. In another one a site might show it in its answer. */
const CARRIERS = ['authorization', 'x-api-key', 'x-goog-api-key'];

export class Keys {
  /** Opens the file `name`, or makes it. With `key` it is encrypted: one that was not is then replaced. An encrypted file is refused with no key or another one. */
  static async open(name, {key} = {}) {
    const keys = new Keys();
    Object.assign(keys, {name, file: await (await navigator.storage.getDirectory()).getFileHandle(name, {create: true}), cipher: null, all: new Map()});
    if (key) {
      if (key.length !== 32) throw new Error('a key of keys has 32 bytes');
      const base = await crypto.subtle.importKey('raw', key, 'HKDF', false, ['deriveKey']);
      // Its own, as the same bytes may open a disk.
      keys.cipher = await crypto.subtle.deriveKey({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: MARK}, base, {name: 'AES-GCM', length: 256}, false, ['encrypt', 'decrypt']);
    }
    await keys.changed(() => false);
    return keys;
  }
  /** Reads the file, has `edit` change the keys, and writes them where it says so. One at a time does this, of all tabs of the site: another one may have added a key or encrypted the file. */
  async changed(edit) {
    await navigator.locks.request(`cosmic keys ${this.name}`, async () => {
      let bytes = new Uint8Array(await (await this.file.getFile()).arrayBuffer()), all;
      const sealed = MARK.every((byte, at) => bytes[at] === byte), plain = !sealed && bytes.length > 0;
      if (sealed) {
        if (!this.cipher) throw new Error(`${this.name} is encrypted, and no key was given`);
        const iv = bytes.subarray(MARK.length, MARK.length + IV);
        try { bytes = new Uint8Array(await crypto.subtle.decrypt({name: 'AES-GCM', iv}, this.cipher, bytes.subarray(MARK.length + IV))); } catch { throw new Error(`${this.name} is encrypted with another key, or damaged`); }
      }
      // The parser's own words may hold a part of a key.
      try { all = new Map(Object.entries(JSON.parse(decoder.decode(bytes) || '{}'))); } catch { throw new Error(`${this.name} is no file of keys`); }
      if (edit(all) || (plain && this.cipher)) await this.write(all);
      this.all = all;
    });
  }
  async write(all) {
    let bytes = encoder.encode(JSON.stringify(Object.fromEntries(all)));
    if (this.cipher) {
      const iv = crypto.getRandomValues(new Uint8Array(IV));
      bytes = new Blob([MARK, iv, await crypto.subtle.encrypt({name: 'AES-GCM', iv}, this.cipher, bytes)]);
    }
    const out = await this.file.createWritable();
    await out.write(bytes);
    await out.close();
  }
  /** The hosts that have a key. */
  hosts() { return [...this.all.keys()]; }
  /** Keeps `value` as the key for `host`, a name with a port where that is not 443, or with null forgets it. */
  async keep(host, value) {
    const name = new URL(`https://${host}`).host;
    if (name !== host.toLowerCase().replace(/:443$/, '')) throw new Error('a key is for the name of a host, such as api.example.com');
    if (value !== null && !(typeof value === 'string' && /^[!-~]+$/.test(value))) throw new Error(`the key for ${name} is not of visible ASCII alone, as a header carries it`);
    await this.changed(all => { if (value === null) all.delete(name); else all.set(name, value); return true; });
  }
}

/**
 * Puts the keys into requests, and signs the person in to `services`. This is the work of a `cosmic machine` that runs no program (`Machine.Asked` in
 * cosmic/machine.tl). It runs beside the host with the programs, so that they cannot reach its memory. It starts at the first request that needs it.
 *
 * `keys` is the file of the keys. `module` and `cosmic` are the core and the program of cosmic, as `loadProgram` gives them. `services` has a
 * `Machine.Service` for each service, and `drops`, the headers that it does not let a page send. `reach` makes the requests of a sign-in, as `fetch` does.
 * `fault` hears what goes wrong beside the requests.
 */
export class Signer {
  constructor({keys, module, cosmic, services = [], reach = (url, how) => fetch(url, how), fault = console.error, args = ['cosmic', '--database', '/cosmic.db', 'machine']}) {
    Object.assign(this, {keys, module, cosmic, services, reach, fault, args, host: null, last: 0, sent: new Map(), waits: new Map(), going: new Set(), stored: Promise.resolve(), lost: null});
  }
  /** The name in the file of the keys for what the machine knows of a sign-in. It has a space, so it is not the name of a host with a key. */
  static name(host) { return `sign-in ${host}`; }
  tells(request) { this.host.stdin.push(encoder.encode(JSON.stringify(request) + '\n')); }
  /** Starts the machine. */
  starts() {
    const decoder = new TextDecoder(), said = [];
    let rest = '';
    const host = this.host = new Host({args: this.args, workers: globalThis.crossOriginIsolated ?? false, env: {PATH: '/bin', TERM: 'dumb', HOME: '/'}, files: {'/cosmic.db': this.cosmic}, schemes: {tls: fetching(this.reach)}, out: (fd, bytes) => {
      if (fd !== 1) return void said.push(bytes.slice());
      const lines = (rest + decoder.decode(bytes, {stream: true})).split('\n');
      rest = lines.pop();
      for (const line of lines) this.hears(JSON.parse(line));
    }});
    host.stdin.opened();
    host.run(this.module).then(async code => { throw new Error(`the machine of the keys ended with status ${code}: ${await new Blob(said).text()}`); }).catch(error => {
      this.host = null; this.lost = null; this.sent.clear();
      for (const {reject} of this.waits.values()) reject(error);
      this.waits.clear();
    });
    for (const {name, host: its, code, token, how} of this.services) this.tells({id: Signer.name(its), service: {name, host: its, code, token, how, state: this.keys.all.get(Signer.name(its))}});
  }
  hears({id, error, signed, sign_in}) {
    if (sign_in) {
      const {host, state, key} = sign_in, before = this.sent.get(host);
      if (key === undefined) this.sent.delete(host); else this.sent.set(host, key);
      this.stored = this.stored.then(() => this.keys.changed(all => {
        // The person can have typed a key of their own meanwhile, or another tab has a newer token.
        if (all.get(host) !== before) return false;
        all.set(Signer.name(host), state);
        if (key === undefined) all.delete(host); else if (key !== before) all.set(host, key);
        return true;
      })).catch(why => { this.lost = new Error(`the sign-in to ${host} is not stored: ${why.message}`); });
      return;
    }
    const wait = this.waits.get(id);
    this.waits.delete(id);
    if (!wait) return this.fault(error);
    // A token for renewal works only once, so the new one is stored before a program goes on.
    this.stored.then(() => {
      const {lost} = this;
      this.lost = null;
      if (signed && !lost) wait.resolve(signed); else wait.reject(lost ?? new Error(error));
    });
  }
  /** Asks the machine about a request. */
  async asks(sign) {
    // Another sign-in can end during the wait, and the keys are the file's only after all of them.
    for (let stored; stored !== this.stored;) await (stored = this.stored);
    if (!this.host) this.starts();
    // Another tab can have changed the keys too.
    for (const host of new Set([...this.sent.keys(), ...this.keys.all.keys()])) {
      const value = this.keys.all.get(host);
      if (host.includes(' ') || value === this.sent.get(host)) continue;
      this.tells({id: '', key: {host, value}});
      if (value === undefined) this.sent.delete(host); else this.sent.set(host, value);
    }
    const id = String(++this.last), {promise, ...wait} = Promise.withResolvers();
    this.waits.set(id, wait);
    this.tells({id, sign});
    return promise;
  }
  /** Waits until what the services answer now is stored. */
  async rests() { await Promise.allSettled([...this.going]); await this.stored; }
  /**
   * Returns `reach`, which makes a request as `fetch` does, with the key of the request's host in place of its name. It fails if there is no key. `fetching`
   * of worker_http.mjs follows no redirect of a request with a key. The browser follows that of a service, such as to a repository with a new name, and
   * takes `authorization` away if the host changes.
   */
  signed(reach) {
    return async (url, how) => {
      // `fetch` sends `post` as POST.
      const method = (how.method ?? 'GET').toUpperCase();
      const {host, origin, pathname, href} = new URL(url), service = this.services.find(it => it.host === host), headers = new Headers(how.headers);
      for (const drop of service?.drops ?? []) headers.delete(drop);
      const signs = method === 'POST' && this.services.some(it => [it.code, it.token].includes(origin + pathname)), has = CARRIERS.filter(name => /key:|^basic /i.test(headers.get(name)));
      if (signs || has.length) {
        const asked = this.asks({url: href, method, headers: Object.fromEntries(has.map(name => [name, headers.get(name)])), body: signs ? await new Response(how.body).text() : undefined});
        this.going.add(asked);
        const {headers: given, answer} = await asked.finally(() => this.going.delete(asked));
        if (answer) return new Response(answer.body, {status: answer.status, headers: {'content-type': 'application/json'}});
        if (signs) throw new Error(`the machine of the keys does not know the service at ${origin}${pathname}`);
        for (const name of has) if (given[name] === undefined) headers.delete(name); else headers.set(name, given[name]);
      }
      return reach(url, {...how, headers, ...service && {redirect: 'follow'}});
    };
  }
}
