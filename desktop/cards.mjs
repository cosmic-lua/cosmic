// The previews of the addresses in chat apps: for each scene of scenes.js, and for the bare address, a picture of the
// sky and a terminal with the scene's first line and command, and the tags that name it. `node cards.mjs DIR INDEX`
// draws what DIR/cards lacks and writes DIR/NAME.html for each, and for its former name, from the page INDEX.
//
// Chat apps keep a picture by its address, so its name says what it shows. The page itself loads none. Playwright draws them.
import {createHash} from 'crypto'; import fs from 'fs'; import {createRequire} from 'module'; import path from 'path';
import {MOTD} from '../cmd/cosmic/static/desktop/hints.js';
import {FORMER, SCENES} from '../cmd/cosmic/static/desktop/scenes.js';

const SITE = 'https://use.cosmic.as/', WIDE = 1200, TALL = 630, web = new URL('../cmd/cosmic/static/desktop/', import.meta.url).pathname;
const [, , to, index] = process.argv, page = fs.readFileSync(index, 'utf8');
const safe = text => text.replace(/[&<>"]/g, one => `&#${one.charCodeAt(0)};`);

/** What a card says: a scene's own `card`, or its title, the first paragraph of its words and the first line to type. */
function card([name, {title = 'cosmic', motd = MOTD, card: own = {}}]) {
  const [line] = motd.trim().split('\n\n'), [, types] = /^(?:Then )?type:? (.+?)\.?(?: \(.*\))?$/im.exec(motd) ?? [];
  return {name, title, line, types: types ?? 'help', ...own};
}
/** The picture as a page: its size is what a chat shows at a third or less, so the letters are large. */
const picture = ({name, line, types}) => `<!doctype html><meta charset="utf-8"><link rel="stylesheet" href="style.css"><style>
  body { background: #0a0a0a; }
  #sky { position: absolute; top: 0; left: 0; width: 720px; height: 378px; transform: scale(${1 / 1.2}); transform-origin: 0 0; }
  section { zoom: .5; position: absolute; inset: 74px 96px; display: flex; flex-direction: column; border: 2px solid #2a2a2a; border-radius: 18px; background: rgb(17 17 17 / .8); overflow: hidden; }
  h1 { margin: 0; padding: 18px 32px; border-bottom: 2px solid #2a2a2a; font: 600 26px/1.3 Plex; color: #a3a3a3; }
  div { flex: 1; display: flex; flex-direction: column; justify-content: center; gap: 40px; padding: 0 44px 8px; font: 48px/1.35 "Plex Mono"; color: #fafafa; }
  p { margin: 0; text-wrap: balance; } p + p { font-size: ${types.length > 32 ? 34 : 46}px; overflow-wrap: anywhere; text-wrap: pretty; } u { display: inline-block; text-decoration: none; } b { font-weight: 400; color: #97c4ff; }
  i { display: inline-block; width: .6em; height: 1.1em; margin-left: .1em; vertical-align: -.18em; background: #97c4ff; }
</style><canvas id="sky"></canvas><section><h1>${safe(new URL(name, SITE).href.replace('https://', '').replace(/\/$/, ''))}</h1><div><p>${safe(line)}</p><p><b>~ $</b> ${types.split(' ').map(word => `<u>${safe(word)}</u>`).join(' ')}<i></i></p></div></section>
<script type="module">import {sky} from './stars.js'; sky(document.querySelector('canvas')); await Promise.all(['400 20px "Plex Mono"', '600 20px Plex'].map(one => document.fonts.load(one))); document.title = 'drawn';</script>`;

const all = [['', {}], ...Object.entries(SCENES)].map(card), looks = ['style.css', 'stars.js'].map(name => fs.readFileSync(web + name));
fs.mkdirSync(path.join(to, 'cards'), {recursive: true});
for (const one of all) {
  const hash = createHash('sha256').update(picture(one)); for (const look of looks) hash.update(look);
  one.file = `cards/${one.name || 'cosmic'}-${hash.digest('hex').slice(0, 10)}.png`;
}
const lacking = all.filter(({file}) => !fs.existsSync(path.join(to, file)));
if (lacking.length) {
  const {chromium} = createRequire(import.meta.url)('playwright'), browser = await chromium.launch();
  const tab = await browser.newPage({viewport: {width: WIDE / 2, height: TALL / 2}, deviceScaleFactor: 2, reducedMotion: 'reduce'});
  for (const one of lacking) {
    await tab.route('http://card/**', route => { const {pathname} = new URL(route.request().url()); return pathname === '/' ? route.fulfill({contentType: 'text/html', body: picture(one)}) : route.fulfill({path: path.join(web, path.normalize(pathname))}); });
    await tab.goto('http://card/'); await tab.waitForFunction(() => document.title === 'drawn');
    await tab.screenshot({path: path.join(to, one.file)}); await tab.unrouteAll();
  }
  await browser.close();
}
for (const {name, title, line, file} of all) {
  const tags = [['name', 'description', line], ['property', 'og:type', 'website'], ['property', 'og:site_name', 'cosmic'], ['property', 'og:title', title], ['property', 'og:description', line],
    ['property', 'og:url', SITE + name], ['property', 'og:image', SITE + file], ['property', 'og:image:type', 'image/png'], ['property', 'og:image:width', WIDE], ['property', 'og:image:height', TALL],
    ['property', 'og:image:alt', `A terminal under a night sky. ${line}`], ['name', 'twitter:card', 'summary_large_image']];
  const names = [name || 'index', ...Object.keys(FORMER).filter(former => FORMER[former] === name)];
  for (const each of names) fs.writeFileSync(path.join(to, `${each}.html`), page.replace('<title>cosmic</title>', () => [`<title>${safe(title)}</title>`, ...tags.map(([kind, what, says]) => `<meta ${kind}="${what}" content="${safe(String(says))}">`)].join('\n')));
}
