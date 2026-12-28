// Keys of a person that the programs of a page use and cannot read. The page keeps them outside of the host, in the browser's private storage. A program
// writes `key:HOST` in place of the key for HOST, and the key takes its place as the request leaves for HOST:
//
//   const keys = await Keys.open('keys.json', {key});   // `key` is 32 bytes, as of passkey.mjs, or none for a file that is not encrypted
//   await keys.keep('api.example.com', 'sk-...');
//   const host = new Host({schemes: {tls: fetching(keys.signed(fetch))}});
//
// The program then sends `authorization: Bearer key:api.example.com`. What HOST answers goes to the program as it is, so a site that shows what
// it was sent shows it the key too.

const encoder = new TextEncoder(), decoder = new TextDecoder(), MARK = encoder.encode('cosmic keys 1\n'), IV = 12;
/** The headers that a key signs by, as in internal/cosmic/relay_credential.tl. In another one a site might show it in its answer. */
const CARRIERS = ['authorization', 'x-api-key', 'x-goog-api-key'];
const SCHEMES = /^((?:bearer|token|bot|key|apikey) )?([^ ]+)$/i, BASIC = /^(basic )([^ ]+)$/i;

/** `value`, a header's, with `key` in the place of `name` where that is its whole credential, or the user or password of a Basic one; else null. */
function filled(value, name, key) {
  const [, scheme = '', given] = value.match(SCHEMES) ?? [], [, basic, pair] = value.match(BASIC) ?? [];
  if (given?.toLowerCase() === name) return scheme + key;
  let text;
  try { text = atob(pair ?? ''); } catch { return null; }
  const lower = text.toLowerCase();
  if (lower.startsWith(`${name}:`)) return basic + btoa(key + text.slice(name.length));
  // A user has no colon.
  return lower.indexOf(`:${name}`) === lower.indexOf(':') && lower.endsWith(`:${name}`) ? basic + btoa(text.slice(0, -name.length) + key) : null;
}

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
  /** `reach`, which makes a request as `fetch` does, with the key of the request's host in place of its name. It fails where there is none. `fetching` of
   *  worker_http.mjs follows no redirect of a request with a key. */
  signed(reach) {
    return async (url, how) => {
      const {host} = new URL(url), name = `key:${host}`, headers = new Headers(how.headers);
      for (const carrier of CARRIERS) {
        const key = this.all.get(host), value = filled(headers.get(carrier) ?? '', name, key);
        if (value === null) continue;
        if (key === undefined) throw new Error(`there is no key for ${host}`);
        headers.set(carrier, value);
      }
      return reach(url, {...how, headers});
    };
  }
}
