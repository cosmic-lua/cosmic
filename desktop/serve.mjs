// Serves cmd/cosmic/static/desktop with the programs of out/, or the folder named, on the loopback at 8090, or the port named, as GitHub Pages would: no headers of its
// own. For tests.
import http from 'http'; import fs from 'fs'; import path from 'path';
const at = name => new URL(name, import.meta.url).pathname;
const roots = process.argv[2] ? [process.argv[2]] : [at('../cmd/cosmic/static/desktop/'), at('out/')], types = {png: 'image/png', webmanifest: 'application/manifest+json', md: 'text/markdown', json: 'application/json', html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', tl: 'text/plain; charset=utf-8', wasm: 'application/wasm', woff2: 'font/woff2'};
http.createServer((q, r) => {
  const name = /^\/your-[a-z-]+$/.test(q.url) ? 'index.html' : path.normalize(new URL(q.url, 'http://x').pathname).replace(/\/$/, '/index.html');
  const file = roots.map(root => path.join(root, name)).find((file, i) => file.startsWith(roots[i]) && fs.statSync(file, {throwIfNoEntry: false})?.isFile());
  if (!file) return r.writeHead(404).end();
  // As the service worker does (`held` in sw.js), which works on a laid out site alone.
  if (q.url.endsWith('/frame.html?held')) return r.writeHead(200, {'Content-Type': 'text/html', ...(process.env.UNHELD ? {} : {'Connection-Allowlist': '(response-origin)'})}).end(fs.readFileSync(file, 'utf8').replace('<meta charset="utf-8">', process.env.UNHELD ? '$&' : '$&<meta name="held">'));
  r.writeHead(200, {'Content-Type': types[path.extname(file).slice(1)] ?? 'application/octet-stream'}); fs.createReadStream(file).pipe(r);
}).listen(Number(process.argv[3] ?? 8090), '127.0.0.1', () => console.log('up'));
