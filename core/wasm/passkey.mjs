// Gets a key of 32 bytes from a passkey, for a page: the key of an encrypted `cosmic.volume` or SQLite database, say, which knows nothing of
// passkeys. The page hands it to the program that opens the volume, on its standard input for one. Nothing here keeps it.
//
//   const {id, key} = await makePasskey('notes');   // once
//   const {id, key} = await askPasskey();           // later, also on another device that has the passkey
//
// A password manager can take a while to store a new passkey, and an ask before that fails. A page for a person creates it in one step, keeps the id at
// once, and asks at the next press. A second try is then for the same passkey, and does not make another one:
//
//   const {id, key} = await createPasskey('notes');   // `key` only where the browser gives it with the new passkey
//   const {key} = await askPasskey({id});
//
// The same passkey gives the same key at each ask, for all that the page locks with it, from its PRF extension, and nothing else gives it: who loses the passkey loses what the key
// opens. Both need a window, as a web worker has no `navigator.credentials`.
// A password manager's extension may answer for the browser, and hand its bytes over in another form: only one that can be read in one way is taken.

const encoder = new TextEncoder(), salt = encoder.encode('cosmic: a key of a passkey, 1');

const bytesOf = value => {
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength).slice();
  if (Object.prototype.toString.call(value) === '[object ArrayBuffer]') return new Uint8Array(value).slice();
  if (typeof value === 'string' && /^[\w+/-]+={0,2}$/.test(value)) {
    try { return Uint8Array.from(atob(value.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/, '')), char => char.charCodeAt(0)); } catch { return null; }
  }
  if (value && typeof value === 'object') {
    if (value.type === 'Buffer' && Array.isArray(value.data)) value = value.data;
    const all = Array.isArray(value) ? value : Object.keys(value).every((key, i) => key === String(i)) ? Object.values(value) : [];
    if (all.length && all.every(byte => Number.isInteger(byte) && byte >= 0 && byte < 256)) return Uint8Array.from(all);
  }
  return null;
};

/** The key from the answer `got` of the browser, or undefined where the answer has none. */
async function keyOf(got) {
  const found = got.getClientExtensionResults().prf?.results?.first;
  if (!found) return undefined;
  const secret = bytesOf(found);
  if (secret?.length !== 32) throw new Error("this passkey's answer has a form that this page does not know");
  const base = await crypto.subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: encoder.encode('cosmic key 1')}, base, 256));
}

/** Asks for the passkey `id`, or with none, one that the person chooses of those of this site: which one it was, and its key. `signal` ends the ask. */
export async function askPasskey({id, signal} = {}) {
  const got = await navigator.credentials.get({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)), rpId: location.hostname,
    allowCredentials: id ? [{type: 'public-key', id}] : [], userVerification: 'required', extensions: {prf: {eval: {first: salt}}}}});
  const key = await keyOf(got), named = id ?? bytesOf(got.rawId) ?? bytesOf(got.id);
  if (!key) throw new Error('this passkey cannot make a key: it has no PRF extension; another browser or passkey may');
  if (!named) throw new Error("this passkey's answer has a form that this page does not know");
  return {id: named, key};
}

/** Makes a passkey of this site, which its keeper lists as `title`: which one it is, and its key if the browser gives it already. That key has not been
 *  asked for the way a later page will, so before a page locks something with it, it asks. `site` is what the browser calls the site. */
export async function createPasskey(title, {site = location.hostname, signal} = {}) {
  const made = await navigator.credentials.create({signal, publicKey: {challenge: crypto.getRandomValues(new Uint8Array(32)),
    rp: {id: location.hostname, name: site}, user: {id: crypto.getRandomValues(new Uint8Array(16)), name: title, displayName: title},
    pubKeyCredParams: [{type: 'public-key', alg: -7}, {type: 'public-key', alg: -8}, {type: 'public-key', alg: -257}],
    authenticatorSelection: {residentKey: 'required', userVerification: 'required'}, extensions: {prf: {eval: {first: salt}}}}});
  const id = bytesOf(made.rawId) ?? bytesOf(made.id);
  if (!id) throw new Error("the new passkey's name has a form that this page does not know");
  // The passkey is there, so an answer that cannot be read only means that the page asks.
  return {id, key: await keyOf(made).catch(() => undefined)};
}

/** Makes a passkey as `createPasskey` does, and asks for it at once. Where that ask fails, the passkey is there, for `askPasskey`. */
export async function makePasskey(title, how = {}) {
  const {id} = await createPasskey(title, how);
  // Asked the way a later page will ask, not taken from the answer above: what is locked with it can then be opened.
  return askPasskey({id, signal: how.signal});
}
