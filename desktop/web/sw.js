// Lets the page start with no network, and be installed as an app. It lies at the root of the site; publish.sh puts it there.
//
// Each version of the page is a folder named by what it holds, so a file of one never changes: it is kept, and served from
// here. The page itself is asked of the network first, so a new version, or a sw.js that ends this one (sw-off.js),
// always gets through; what is kept answers only where the network does not. A version is served from here once all of
// it is kept, so that none is ever half old.
const KEEP = 'desk-', VERSION = /^\/([0-9a-f]{10})\//, WAIT = 4000;
const scenes = /^\/(an?-[a-z-]+|index)?(\.html)?$/;

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));

/** Keeps the version that `page`, an answer with the page, names, and drops those that are neither it nor `used`. */
async function keep(page, used) {
  const version = /src="([0-9a-f]{10})\/app\.js"/.exec(await page.clone().text())?.[1];
  if (!version) return;
  const cache = await caches.open(KEEP + version);
  if (!await cache.match('/')) await whole(cache, version, page);
  if (used) for (const name of await caches.keys()) if (name.startsWith(KEEP) && name !== KEEP + version && name !== KEEP + used) await caches.delete(name);
}
async function whole(cache, version, page) {
  const list = await fetch(`/${version}/files.json`);
  if (!list.ok) throw new Error('no list of the files of ' + version);
  for (const name of await list.json()) {
    const url = `/${version}/${name}`;
    if (!await cache.match(url)) await cache.add(url);
  }
  // The page last: it says that the rest is there.
  await cache.put('/', page);
}
/** The page of the newest version that is kept whole, or undefined. */
async function kept() {
  for (const name of (await caches.keys()).reverse()) if (name.startsWith(KEEP)) { const page = await (await caches.open(name)).match('/'); if (page) return page; }
}
async function page(event) {
  const old = await kept(), stop = new AbortController(), timer = old && setTimeout(() => stop.abort(), WAIT);
  try {
    const fresh = await fetch(event.request.url, {cache: 'no-cache', signal: stop.signal});
    if (fresh.ok || !old) { if (fresh.ok) event.waitUntil(keep(fresh.clone()).catch(() => {})); return fresh; }
  } catch (error) { if (!old) throw error; } finally { clearTimeout(timer); }
  return old;
}
async function file(event) {
  return await caches.match(event.request.url) ?? fetch(event.request);
}
self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  if (event.request.method !== 'GET' || url.origin !== location.origin) return;
  if (event.request.mode === 'navigate' && scenes.test(url.pathname)) event.respondWith(page(event));
  else if (VERSION.test(url.pathname)) event.respondWith(file(event));
});
// The first visit is over before this runs: the page asks it to keep what it has loaded. That page has the tab's store,
// which one page at a time can have, so no version but its own, `event.data.keep`, is in use.
self.addEventListener('message', event => { if (event.data.keep) event.waitUntil(fetch('/', {cache: 'no-cache'}).then(fresh => fresh.ok && keep(fresh, event.data.keep)).catch(() => {})); });
