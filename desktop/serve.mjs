// Serves cmd/cosmic/static/desktop with the programs of out/, or the folder named, on the loopback at 8090, or the port named, by the site's rules (`_redirects`)
// and with no headers of its own. For tests.
import http from 'http'; import fs from 'fs'; import path from 'path';
const at = name => new URL(name, import.meta.url).pathname;
const roots = process.argv[2] ? [process.argv[2]] : [at('../cmd/cosmic/static/desktop/'), at('out/'), at('out/pages/')], types = {txt: 'text/plain; charset=utf-8', png: 'image/png', webmanifest: 'application/manifest+json', md: 'text/markdown', json: 'application/json', html: 'text/html; charset=utf-8', js: 'text/javascript', mjs: 'text/javascript', css: 'text/css', tl: 'text/plain; charset=utf-8', wasm: 'application/wasm', woff2: 'font/woff2'};
const rules = fs.readFileSync(path.join(roots[0], '_redirects'), 'utf8').split('\n').filter(line => line.startsWith('/')).map(line => line.split(' ')).map(([from, to, status]) => [new RegExp(`^${from.replace(/\./g, '\\.').replace(/:(\w+)/g, '(?<$1>[^/]+)')}$`), to, status]);
http.createServer((q, r) => {
  const asked = path.normalize(new URL(q.url, 'http://x').pathname), [from, to, status] = rules.find(([from]) => from.test(asked)) ?? [];
  const name = to?.replace(/:(\w+)/g, (_, part) => from.exec(asked).groups[part]) ?? asked;
  if (status === '301') return r.writeHead(301, {Location: name}).end();
  const lies = name => roots.map(root => path.join(root, name)).find(file => fs.statSync(file, {throwIfNoEntry: false})?.isFile());
  const found = lies(name), file = found ?? lies(path.dirname(name) + '/404.html') ?? lies('404.html');
  if (!file) return r.writeHead(404).end();
  r.writeHead(found ? 200 : 404, {'Content-Type': types[path.extname(file).slice(1)] ?? 'application/octet-stream'}); fs.createReadStream(file).pipe(r);
}).listen(Number(process.argv[3] ?? 8090), '127.0.0.1', () => console.log('up'));
