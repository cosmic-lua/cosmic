// Published as sw.js, this ends the service worker in every browser that has it: each asks for sw.js again when it loads
// the page. It takes away what was kept of the page, and nothing of the tab's own files.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', event => event.waitUntil((async () => {
  for (const name of await caches.keys()) if (name.startsWith('desk-')) await caches.delete(name);
  await self.registration.unregister();
})()));
