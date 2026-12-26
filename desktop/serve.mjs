// Serves cmd/cosmic/static/desktop with the programs of out/, or the folder named, on the loopback at 8090, or the port named, as its host would: no headers of its
// own. For tests.
import http from 'http'; import fs from 'fs'; import path from 'path';
const at = name => new URL(name, import.meta.url).pathname;
const roots = process.argv[2] ? [process.argv[2]] : [at('../cmd/cosmic/static/desktop/'), at('out/'), at('out/pages/')], types = {txt: 'text/plain; charset=utf-8', png: 'image/png', webmanifest: 'application/manifest+json', md: 'text/markdown', json: 'application/json', html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', tl: 'text/plain; charset=utf-8', wasm: 'application/wasm', woff2: 'font/woff2'};
http.createServer((q, r) => {
  const {pathname} = new URL(q.url, 'http://x'), name = path.normalize(pathname).replace(/\/$/, '/index.html');
  const lies = name => roots.map(root => path.join(root, name)).find((file, i) => file.startsWith(roots[i]) && fs.statSync(file, {throwIfNoEntry: false})?.isFile());
  const read = /^\/(docs|errors|guides|help)\/(index\.html$)?/.exec(name);
  if (read?.[2]) return r.writeHead(301, {Location: '/' + read[1]}).end();
  if (!name.endsWith('/index.html') && !lies(name + '.html') && roots.some(root => path.join(root, name).startsWith(root) && fs.statSync(path.join(root, name), {throwIfNoEntry: false})?.isDirectory())) return r.writeHead(301, {Location: name + '/'}).end();
  // As lay.sh has it: the page of `cosmic.template` is a file of the name that the page of `cosmic.template.html` is at.
  const found = read ? lies(name.endsWith('.md') ? name : name + '.html') : lies(name) ?? lies(name + '.html'), lost = lies(path.dirname(name) + '/404.html') ?? lies('404.html'), file = found ?? lost ?? (/^\/(your([-/]|$)|invite$|try\/(?!.*\.txt$))/.test(name) ? lies('index.html') : null);
  if (!file) return r.writeHead(404).end();
  // As the service worker does (`held` in sw.js), which works on a laid out site alone.
  if (q.url.endsWith('/frame.html?held')) return r.writeHead(200, {'Content-Type': 'text/html', ...(process.env.UNHELD ? {} : {'Connection-Allowlist': '(response-origin)'})}).end(fs.readFileSync(file, 'utf8').replace('<meta charset="utf-8">', process.env.UNHELD ? '$&' : '$&<meta name="held">'));
  r.writeHead(found || !lost ? 200 : 404, {'Content-Type': types[path.extname(file).slice(1)] ?? 'application/octet-stream'}); fs.createReadStream(file).pipe(r);
}).listen(Number(process.argv[3] ?? 8090), '127.0.0.1', () => console.log('up'));
