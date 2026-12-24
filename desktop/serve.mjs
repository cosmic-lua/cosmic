// Serves web/ on the loopback, as GitHub Pages would: no headers of its own. For tests.
import http from 'http'; import fs from 'fs'; import path from 'path';
const root = new URL('web/', import.meta.url).pathname, types = {html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', json: 'application/json', wasm: 'application/wasm', woff2: 'font/woff2'};
http.createServer((q, r) => {
  let file = path.join(root, path.normalize(new URL(q.url, 'http://x').pathname).replace(/\/$/, '/index.html'));
  if (/^\/an?-[a-z-]+$/.test(q.url)) file = root + 'index.html';
  if (!file.startsWith(root) || !fs.existsSync(file)) return r.writeHead(404).end();
  r.writeHead(200, {'Content-Type': types[path.extname(file).slice(1)] ?? 'application/octet-stream'}); fs.createReadStream(file).pipe(r);
}).listen(8090, '127.0.0.1', () => console.log('up'));
