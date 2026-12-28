// The service worker of a page that `cosmic pack --page DIR --app` wrote: it keeps every file that files.json names, so that the page starts
// without a network. A page takes it with `navigator.serviceWorker.register('offline.js')`, and `navigator.serviceWorker.ready` resolves once all is kept.
//
// files.json has the SHA-256 of each file, by its path. A load of the page asks the network for that list, and each file it names then comes from
// what is kept with that digest, or from the network where that is new. So one load never mixes the files of two versions, such as
// the parts of a program with the index of another. Where the list does not come, the last one whose files are all here holds.
const HERE = registration.scope, STORE = `offline ${HERE}`, LIST = 'files.json', OWN = 'offline.js';
/** How long a load waits for the list, where it could start without. */
const WAIT_MS = 3000;
/** How many files come at once. */
const AT_ONCE = 6;
/** The headers that say what a page and its workers may do. A file is kept with those it came with, so it is loaded again where the page's change. */
const POLICY = ['cross-origin-opener-policy', 'cross-origin-embedder-policy', 'content-security-policy'];
/** What no longer holds for the bytes that are kept; and a `vary` of `*` is refused by the store. */
const OF_THE_WAY = ['content-encoding', 'content-length', 'vary'];

/** What this load goes by: `files`, the list, and `policy`, the headers of the page. */
let now;
/** The files on their way, by their place in the store, so that none is loaded twice at once. */
const coming = new Map();
let keeping = Promise.resolve();

const place = ({files, policy}, name) => `${HERE}${OWN}?${files[name]}&${encodeURIComponent(policy)}`;
const same = (one, other) => JSON.stringify(one) === JSON.stringify(other);
const known = async what => (await (await caches.open(STORE)).match(`${HERE}${OWN}/${what}`))?.json();
const note = async (what, set) => (await caches.open(STORE)).put(`${HERE}${OWN}/${what}`, new Response(JSON.stringify(set)));

/** The path of the file that `url` names, or undefined where it is not of this page. */
function named(url) {
  const {origin, pathname} = new URL(url), here = new URL(HERE);
  if (origin !== here.origin || !pathname.startsWith(here.pathname)) return undefined;
  try { return decodeURIComponent(pathname.slice(here.pathname.length)).replace(/(^|\/)$/, '$1index.html'); } catch { return undefined; }
}
/** Where the server has the file `name`: it may lead from `index.html` to its folder. */
const address = name => HERE + name.replace(/(^|\/)index\.html$/, '$1').split('/').map(encodeURIComponent).join('/');

async function load(set, name, at) {
  const store = await caches.open(STORE), kept = await store.match(at);
  if (kept) return kept;
  // The browser's own cache may hold an older one.
  for (const cache of ['default', 'reload']) {
    const answer = await fetch(address(name), {cache});
    if (!answer.ok) throw new Error(`${name}: the answer is ${answer.status}`);
    const bytes = await answer.arrayBuffer();
    if (new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)).reduce((hex, byte) => hex + byte.toString(16).padStart(2, '0'), '') !== set.files[name]) continue;
    const headers = new Headers(answer.headers);
    for (const header of OF_THE_WAY) headers.delete(header);
    // A new answer has no address of its own, so a script sees the one it was asked by, with its query.
    const made = new Response(bytes, {headers});
    await store.put(at, made.clone());
    return made;
  }
  throw new Error(`${name} is not the file that ${LIST} names: run \`cosmic pack --page DIR --app\` after each change`);
}
/** The file `name` of `set`. */
async function file(set, name) {
  const at = place(set, name);
  if (!coming.has(at)) coming.set(at, load(set, name, at).finally(() => coming.delete(at)));
  return (await coming.get(at)).clone();
}

/** The list as the network has it now. It is null where the site has none any more. */
async function asked(signal) {
  const [list, page] = await Promise.all([HERE + LIST, HERE].map(url => fetch(url, {cache: 'no-cache', signal})));
  if (list.status === 404) return null;
  if (!list.ok) throw new Error(`${LIST}: the answer is ${list.status}`);
  // A nonce is new in each answer.
  return {files: await list.json(), policy: POLICY.map(name => page.headers.get(name) ?? '').join('\n').replace(/'nonce-[^']*'/g, '')};
}

/** Has every file of `set` here, then lets go of all others. */
async function keep(set) {
  const left = Object.keys(set.files), wanted = new Set(left.map(name => place(set, name)));
  await Promise.all(Array.from({length: AT_ONCE}, async () => { while (left.length) await file(set, left.shift()); }));
  await note('whole', set);
  const store = await caches.open(STORE);
  for (const {url} of await store.keys()) if (url.startsWith(`${HERE}${OWN}?`) && !wanted.has(url)) await store.delete(url);
}
/** One after the other, or the end of one would take the files of the next. */
const keep_next = set => (keeping = keeping.catch(() => {}).then(() => keep(set)));

/** What a load of the page goes by, from here on. */
async function begin(event) {
  const whole = await known('whole');
  let set = whole;
  try { set = await asked(whole && AbortSignal.timeout(WAIT_MS)); } catch { /* There is no network. */ }
  if (set === null) {
    await registration.unregister();
    await caches.delete(STORE);
  } else if (set && !same(set, await known('now'))) await note('now', set);
  if (set && !same(set, whole)) event.waitUntil(keep_next(set).catch(error => console.warn(`this page is not kept: ${error.message}`)));
  return now = set;
}

async function answer(event, name) {
  const {request} = event, set = request.destination === 'document' ? await begin(event) : now ??= await known('now');
  if (set && Object.hasOwn(set.files, name)) try { return await file(set, name); } catch (error) { console.warn(error.message); }
  return fetch(request);
}

addEventListener('install', event => {
  skipWaiting();
  event.waitUntil(asked().then(set => { if (!set) throw new Error(`there is no ${LIST}`); return keep_next(set); }));
});
addEventListener('fetch', event => {
  const {request} = event, name = named(request.url);
  if (request.method === 'GET' && name !== undefined && name !== LIST && name !== OWN && !request.headers.has('range')) event.respondWith(answer(event, name));
});
