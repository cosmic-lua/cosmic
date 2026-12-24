// Serves web/, or the folder named, on the loopback at 8090, or the port named, as GitHub Pages would: no headers of its
// own. For tests.
import http from 'http'; import fs from 'fs'; import path from 'path';
const root = process.argv[2] ?? new URL('web/', import.meta.url).pathname, types = {png: 'image/png', webmanifest: 'application/manifest+json', md: 'text/markdown', json: 'application/json', html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', wasm: 'application/wasm', woff2: 'font/woff2'};
http.createServer((q, r) => {
  let file = path.join(root, path.normalize(new URL(q.url, 'http://x').pathname).replace(/\/$/, '/index.html'));
  if (/^\/(an?|your)-[a-z-]+$/.test(q.url)) file = root + 'index.html';
  if (!file.startsWith(root) || !fs.existsSync(file)) return r.writeHead(404).end();
  r.writeHead(200, {'Content-Type': types[path.extname(file).slice(1)] ?? 'application/octet-stream'}); fs.createReadStream(file).pipe(r);
}).listen(Number(process.argv[3] ?? 8090), '127.0.0.1', () => console.log('up'));
