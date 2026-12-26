// Lets the page start with no network, and be installed as an app. It lies at the root of the site; publish.sh puts it there.
//
// Each version of the page is a folder named by what it holds, so a file of one never changes: it is kept, and served from
// here. The page itself is asked of the network first, so a new version, or a sw.js that ends this one (sw-off.js),
// always gets through; what is kept answers only where the network does not. A version is served from here once all of
// it is kept, so that none is ever half old.
const KEEP = 'desk-', VERSION = /^\/([0-9a-f]{10})\//, WAIT = 4000;
// Not /your: the host sends that on to /your/, and a browser takes no answer of a service worker that was sent on.
const scenes = /^\/(index(\.html)?|invite(\.html)?|try\/[\w.-]+(?<!\.txt)|your[-\/].*)?$/;

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));

/** Keeps the version that `page`, an answer with the page, names, and drops those that are neither it nor `used`, nor that of any tab. */
async function keep(page, used) {
  const version = /src="\/([0-9a-f]{10})\/app\.js"/.exec(await page.clone().text())?.[1];
  if (!version) return;
  const cache = await caches.open(KEEP + version);
  if (!await cache.match('/')) await whole(cache, version, page);
  const open = new Set((await navigator.locks.query()).held.map(({name}) => name));
  for (const name of await caches.keys()) if (name.startsWith(KEEP) && name !== KEEP + version && name !== KEEP + used && !open.has('version ' + name.slice(KEEP.length))) await caches.delete(name);
}
async function whole(cache, version, page) {
  const list = await fetch(`/${version}/files.json`, {cache: 'no-cache'});
  if (!list.ok) throw new Error('no list of the files of ' + version);
  for (const [name, size] of Object.entries(await list.json())) {
    const url = `/${version}/${name}`;
    // What the browser has of it may have come broken, and what is kept here is never asked for again.
    if (!await cache.match(url) && !await kept_whole(cache, url, size, 'default') && !await kept_whole(cache, url, size, 'reload')) throw new Error(url + ' did not load whole');
  }
  // The page last: it says that the rest is there.
  await cache.put('/', page);
}
async function kept_whole(cache, url, size, mode) {
  const answer = await fetch(url, {cache: mode}).catch(() => null);
  if (!answer?.ok || (await answer.clone().blob()).size !== size) return false;
  await cache.put(url, answer);
  return true;
}
/** The page of the newest version that is kept whole, or undefined. */
async function kept() {
  for (const name of (await caches.keys()).reverse()) if (name.startsWith(KEEP)) { const page = await (await caches.open(name)).match('/'); if (page) return page; }
}
// A new version is kept when its page asks, once it has loaded, so that this takes the line from no start.
async function page(event) {
  const old = await kept(), stop = new AbortController(), timer = old && setTimeout(() => stop.abort(), WAIT);
  try {
    const fresh = await fetch(event.request.url, {cache: 'no-cache', signal: stop.signal});
    // The site has a page for some names alone, and answers any other with the same page and a 404: see 404.html in publish.sh.
    if (fresh.ok || !old || fresh.status === 404 && !/^\/(index\.html)?$/.test(new URL(event.request.url).pathname)) return fresh;
  } catch (error) { if (!old) throw error; } finally { clearTimeout(timer); }
  return old;
}
/** The frame around a page that an agent drew. The page takes its rules from it, so with this one the browser connects it to nothing, by an
 *  address of its own neither; the mark tells the frame that it has them. No meta element gives them, and the site's host sends no such header. */
async function held(url) {
  const answer = await caches.match(url) ?? await fetch(url);
  if (!answer.ok) return answer;
  return new Response((await answer.text()).replace('<meta charset="utf-8">', '$&<meta name="held">'), {headers: {'content-type': 'text/html', 'connection-allowlist': '(response-origin)'}});
}
async function file(event) {
  return await caches.match(event.request.url) ?? fetch(event.request);
}
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if (event.request.method !== 'GET' || url.origin !== location.origin) return;
  if (event.request.mode === 'navigate' && scenes.test(url.pathname)) event.respondWith(page(event));
  else if (VERSION.test(url.pathname) && url.pathname.endsWith('/frame.html') && url.search === '?held') event.respondWith(held(url.origin + url.pathname));
  else if (VERSION.test(url.pathname)) event.respondWith(file(event));
});
// The first visit is over before this runs: the page asks it to keep what it has loaded. No version is dropped that is
// its own, `event.data.keep`, or that of another tab, which holds a lock of that name.
self.addEventListener('message', event => { if (event.data.keep) event.waitUntil(fetch('/', {cache: 'no-cache'}).then(fresh => fresh.ok && keep(fresh, event.data.keep)).catch(() => {})); });
