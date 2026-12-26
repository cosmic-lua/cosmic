// Adds the version that the page at SITE has now to the site in DIR, for who has it open: `node before.mjs DIR SITE`.
import fs from 'node:fs';
import path from 'node:path';

const [dir, site] = process.argv.slice(2), AT_ONCE = 8, LETTERS = [...'abcdefgh'];
const got = async (name, may_lack = false) => {
  const answer = await fetch(new URL(name, site), {signal: AbortSignal.timeout(60_000)});
  if (may_lack && answer.status === 404) return null;
  if (!answer.ok) throw new Error(`${name}: ${answer.status}`);
  return Buffer.from(await answer.arrayBuffer());
};
const [, version] = /src="\/([0-9a-f]{10})\/app\.js"/.exec((await got('')).toString()), to = path.join(dir, version);
if (fs.existsSync(to)) { console.log(`${version} is there already`); process.exit(0); }
const sizes = JSON.parse(await got(version + '/files.json')), made = path.resolve(dir) + '.before';
const keep = (name, bytes) => {
  const at = path.join(made, name);
  if (!at.startsWith(made + path.sep)) throw new Error(`${name} is out of the folder`);
  fs.mkdirSync(path.dirname(at), {recursive: true}); fs.writeFileSync(at, bytes);
};
fs.rmSync(made, {recursive: true, force: true});
const left = Object.entries(sizes);
await Promise.all(Array.from({length: AT_ONCE}, async () => {
  for (let one; (one = left.pop());) {
    const [name, size] = one, bytes = await got(`${version}/${name}`);
    if (bytes.length !== size) throw new Error(`${name} has ${bytes.length} bytes, not ${size}`);
    keep(name, bytes);
  }
}));
// What files.json does not list.
keep('files.json', JSON.stringify(sizes)); keep('launcher.bin', await got(version + '/launcher.bin'));
for (const letter of LETTERS) { const bytes = await got(`${version}/builds.db.${letter}`, true); if (!bytes) break; keep(`builds.db.${letter}`, bytes); }
fs.renameSync(made, to);
console.log(version);
