import {spawn} from 'child_process'; import http from 'http'; import fs from 'fs';
// Before the desktop's own server: puts probe.js in the page, and takes what it tells.
const [, , root, port, log] = process.argv, inner = Number(port) + 100;
spawn('node', [root + '/desktop/serve.mjs', '', String(inner)], {stdio: 'inherit'});
const script = new URL('probe.js', import.meta.url).pathname;
http.createServer((q, r) => {
  if (q.url === '/probe-log') { let all = ''; q.on('data', x => { all += x; }); q.on('end', () => { fs.appendFileSync(log, all); r.end('ok'); }); return; }
  if (q.url.startsWith('/probe-mark/')) { fs.appendFileSync(log, `== ${decodeURIComponent(q.url.slice(12))} at ${Date.now() % 1e6}\n`); return r.end('ok'); }
  if (q.url === '/probe.js') return r.writeHead(200, {'Content-Type': 'text/javascript'}).end(fs.readFileSync(script));
  http.get({port: inner, path: q.url}, a => {
    if (q.url !== '/') { r.writeHead(a.statusCode, a.headers); return a.pipe(r); }
    let all = ''; a.on('data', x => { all += x; }); a.on('end', () => r.writeHead(200, {'Content-Type': 'text/html; charset=utf-8'}).end(all.replace('</head>', '<script src="/probe.js"></script></head>').replace('<main', all.includes('</head>') ? '<main' : '<script src="/probe.js"></script><main')));
  }).on('error', () => r.writeHead(502).end());
}).listen(Number(port), '127.0.0.1');
