// Runs the tests of the desktop in Chromium: `node desktop/tests/run.mjs [NAME...]`, after programs.sh. It serves the page
// at 8090 and the stand-in for GitHub at 8091, for its own time, and needs Playwright; CHROME names another browser than Playwright's own. With no name it runs each file here
// but those whose first line says otherwise: `// run.mjs: by hand` (exit, net and way need a tailnet, wco a real window, first times the start, claude a model), `no test`,
// `with NAME`, which runs where the environment has that name (WRANGLER, Cloudflare's), or `parts N`, which run beside each other with PART=1 and on.
import {execFileSync, spawn} from 'node:child_process';
import fs from 'node:fs'; import os from 'node:os'; import path from 'node:path';

const here = import.meta.dirname, tree = path.resolve(here, '../..'), cosmic = tree + '/bin/cosmic';
const work = process.env.COSMIC_DESKTOP_WORK = fs.mkdtempSync(os.tmpdir() + '/cosmic-desktop-'), AT_ONCE = 4, MOST_MS = 280_000;
/** The runs of the test `name`, as its first line says. */
function runs(name) {
  const said = /^\/\/ run\.mjs: (.*)/.exec(fs.readFileSync(`${here}/${name}.cjs`, 'utf8'))?.[1], [, how, what] = /^(with|parts) (\w+)$/.exec(said ?? '') ?? [];
  if (said === undefined) return [name];
  if (said === 'by hand' || said === 'no test') return [];
  if (how === 'with') { if (process.env[what]) return [name]; console.log(`left out: ${name}, without ${what}`); return []; }
  if (how === 'parts' && what > 0) return Array.from({length: what}, (_, i) => `${name} ${i + 1}`);
  throw new Error(`${name}.cjs: its first line says "${said}", which run.mjs does not know`);
}
const names = process.argv.length > 2 ? process.argv.slice(2) : fs.readdirSync(here).filter(file => file.endsWith('.cjs')).flatMap(file => runs(file.slice(0, -4)));

fs.mkdirSync(work + '/hub', {recursive: true});
const git = (...words) => execFileSync('git', ['-C', work + '/hub', '-c', 'user.name=t', '-c', 'user.email=t@example.com', ...words], {stdio: 'ignore'});
git('init', '-q', '-b', 'main');
fs.writeFileSync(work + '/hub/README.md', '# repo\n'); fs.writeFileSync(work + '/hub/hi.tl', 'print("hi")\n'); fs.writeFileSync(work + '/hub/run.sh', '#!/bin/sh\necho run\n', {mode: 0o755});
fs.symlinkSync('hi.tl', work + '/hub/link.tl');
git('add', '-A'); git('commit', '-qm', 'first');
fs.writeFileSync(work + '/hub/a.txt', 'a\n'); git('add', '-A'); git('commit', '-qm', 'second');

const kids = [spawn('node', [tree + '/desktop/serve.mjs'], {stdio: 'inherit'}), spawn(cosmic, [here + '/github.tl', work + '/hub'], {stdio: 'inherit'})];
const over = () => { for (const kid of kids) kid.kill(); };
process.on('exit', over); process.on('SIGINT', () => process.exit(130));
// A cosmic older than its tree builds itself anew first.
for (const port of [8090, 8091]) for (let left = 240; ; left--) {
  try { await fetch(`http://127.0.0.1:${port}/`); break; } catch (error) { if (!left) throw error; }
  await new Promise(done => setTimeout(done, 250));
}

const failed = [];
async function one(name) {
  const [file, part] = name.split(' '), began = Date.now(), out = [];
  const status = await new Promise(done => {
    const child = spawn('node', [`${here}/${file}.cjs`], {env: {...process.env, ...(process.env.CHROME ? {NODE_OPTIONS: `--require ${here}/chrome.cjs`} : {}), ...(part ? {PART: part, PROF: `${work}/${file}-${part}`} : {})}, timeout: MOST_MS});
    child.stdout.on('data', part => out.push(part)); child.stderr.on('data', part => out.push(part)); child.on('close', (code, signal) => done(signal ?? code));
  });
  if (status !== 0) { failed.push(name); console.log(Buffer.concat(out).toString().slice(-3000)); }
  console.log(`${status === 0 ? 'ok  ' : 'FAIL'} ${name}, ${Math.round((Date.now() - began) / 1000)} s${status === 0 ? '' : `: ${status}`}`);
}
const left = [...names];
await Promise.all(Array.from({length: AT_ONCE}, async () => { while (left.length) await one(left.shift()); }));
// Four browsers at once may starve one of them: what failed runs once more, alone, and has to pass then.
const again = failed.splice(0);
if (again.length) console.log(`once more, alone: ${again.join(', ')}`);
for (const name of again) await one(name);
console.log(failed.length ? `${failed.length} of ${names.length} failed: ${failed.join(', ')}` : `${names.length} passed${again.length ? `, ${again.length} of them at the second try: ${again.join(', ')}` : ''}`);
if (!failed.length) fs.rmSync(work, {recursive: true}); else console.log(`profiles and pictures are in ${work}`);
process.exit(failed.length ? 1 : 0);
