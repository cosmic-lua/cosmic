// The store is encrypted from the start, by a key that is random. That lies beside it, until the passkey seals it: the passkey's PRF
// gives a secret that only it can make, which wraps the key. So a lock, or its end, changes one small file.
// A password manager's extension may answer for the browser, and hand its bytes over in another form: only one that can
// be read in one way is taken.
import {from64, to64} from './kernel.js';

const encoder = new TextEncoder();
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

export const Lock = {
  /** Ends what the browser asks now. */
  over: new AbortController(),
  salt: encoder.encode('tab: the key of the store, 1'),
  async wrap(secret, use) {
    const base = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveKey']);
    return crypto.subtle.deriveKey({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: encoder.encode('tab wrap 1')}, base, {name: 'AES-GCM', length: 256}, false, [use]);
  },
  async secret(id, signal) { return (await this.ask(id, signal)).secret; },
  /** What a new passkey is called where its keeper lists it, so that the person can tell one from another: the desktop `desk` that it opens, when it was made, and on what. */
  title(desk) {
    const at = new Date(), two = n => String(n).padStart(2, '0');
    // Android says that it is Linux too, and an iPad that it is a Mac.
    const on = ['iPhone', 'iPad', 'Android', 'Mac', 'Windows', 'CrOS', 'Linux'].find(name => navigator.userAgent.includes(name)) ?? 'browser';
    return `cosmic ${desk}, ${at.getFullYear()}-${two(at.getMonth() + 1)}-${two(at.getDate())} ${[at.getHours(), at.getMinutes(), at.getSeconds()].map(two).join(':')}, ${on === 'Mac' && navigator.maxTouchPoints > 1 ? 'iPad' : on}`;
  },
  /** What the passkey `id` gives, or with none, the one that the person chooses: that, which one it was, and its title, '' where it says none. */
  async ask(id, signal = this.over.signal) {
    const got = await navigator.credentials.get({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)), rpId: location.hostname,
      allowCredentials: id ? [{type: 'public-key', id}] : [], userVerification: 'required', extensions: {prf: {eval: {first: this.salt}}}}});
    const found = got.getClientExtensionResults().prf?.results?.first;
    if (!found) throw new Error('This passkey cannot make a key (no PRF). Another browser or passkey may.');
    const secret = FORM.bytes(found);
    if (secret?.length !== 32) throw new Error(`This passkey's answer has a form that this page does not know (${FORM.name(found)}).`);
    // The title is the end of what names its user, so another device learns it too.
    return {id: id ?? FORM.bytes(got.rawId) ?? FORM.bytes(got.id), secret, title: new TextDecoder().decode(FORM.bytes(got.response?.userHandle)?.slice(16))};
  },
  /** A new passkey for the desktop `desk`: which one it is, its secret, its title, and the lock of `key`, the store's, that it opens. */
  async make(signal, key, desk) {
    const title = this.title(desk), user = new Uint8Array([...crypto.getRandomValues(new Uint8Array(16)), ...encoder.encode(title)]);
    const made = await navigator.credentials.create({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)),
      rp: {id: location.hostname, name: 'cosmic'}, user: {id: user, name: title, displayName: title},
      pubKeyCredParams: [{type: 'public-key', alg: -7}, {type: 'public-key', alg: -8}, {type: 'public-key', alg: -257}],
      authenticatorSelection: {residentKey: 'preferred', userVerification: 'required'}, extensions: {prf: {}}}});
    const id = FORM.bytes(made.rawId) ?? FORM.bytes(made.id);
    try {
      // One that answers for the browser may not have heard that this is over.
      signal.throwIfAborted();
      if (!id) throw new Error(`The new passkey's name has a form that this page does not know (${FORM.name(made.rawId)}).`);
      // Asked the way an unlock will ask, not taken from the answer above: what is locked with it can then be opened.
      const secret = await this.secret(id, signal);
      return {id, secret, title, lock: await this.seal({id, secret, title}, key)};
    } catch (error) {
      // Nothing uses the passkey: its keeper may drop it.
      if (id) PublicKeyCredential.signalUnknownCredential?.({rpId: location.hostname, credentialId: to64(id).replace(/\+/g, '-').replace(/\//g, '_').replace(/=/g, '')}).catch(() => {});
      throw error;
    }
  },
  /** `key`, the store's, as the lock that `secret`, of the passkey `id`, opens. It says what that is called, as nothing else can be read then. */
  async seal({id, secret, title}, key) {
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt({name: 'AES-GCM', iv}, await this.wrap(secret, 'encrypt'), key);
    return {id: to64(id), title, iv: to64(iv), sealed: to64(new Uint8Array(sealed))};
  },
  /** The store's key, which lies in `lock`. */
  async open({id, iv, sealed}) {
    const wrap = await this.wrap(await this.secret(from64(id)), 'decrypt');
    const key = await crypto.subtle.decrypt({name: 'AES-GCM', iv: from64(iv)}, wrap, from64(sealed)).catch(() => { throw new Error('This passkey gave another secret than the one that locked this desktop.'); });
    return new Uint8Array(key);
  },
};
