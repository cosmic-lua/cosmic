// The previews of the addresses in chat apps: for each scene of cmd/cosmic/tabos/story.tl, for the bare address and for /invite, a picture of the
// sky and a terminal with the scene's first line and command, and the tags that name it. `node cards.mjs DIR INDEX`
// draws what DIR/cards lacks and writes DIR/your/NAME.html for each, and DIR/your-NAME.html for its older address, from the page INDEX, and DIR/invite.html.
//
// Chat apps keep a picture by its address, so its name says what it shows. The page itself loads none. Playwright draws them.
import {createHash} from 'crypto'; import fs from 'fs'; import {createRequire} from 'module'; import path from 'path';

const SITE = 'https://use.cosmic.as/', WIDE = 1200, TALL = 630, web = new URL('../cmd/cosmic/static/desktop/', import.meta.url).pathname;
const [, , to, index] = process.argv, page = fs.readFileSync(index, 'utf8');
const safe = text => text.replace(/[&<>"]/g, one => `&#${one.charCodeAt(0)};`);

/** What stands in the string of Teal that follows `name = ` in `text`. */
const said = (text, name) => { const [, , held] = new RegExp(`${name} = (["'])((?:\\\\.|(?!\\1).)*)\\1`).exec(text); return held.replace(/\\(27|.)/g, (_, one) => ({n: '\n', 27: '\x1b', a: '\x07'})[one] ?? one); };
const story = fs.readFileSync(new URL('../cmd/cosmic/tabos/story.tl', import.meta.url), 'utf8'), [, plain] = /^local PLAIN .*? = (\{.*\})$/m.exec(story);
const SCENES = [...story.matchAll(/^  \["([a-z-]+)"\] = \{ title = ([^]*?) \},\n/gm)].map(([all, name]) => [name, {title: said(all, 'title'), motd: said(all, 'motd')}]);
/** What a card says: a scene's title, the first paragraph of its words and the line that it offers. */
function card([name, {title, motd}]) {
  const [line] = motd.trim().split('\n\n'), [, types] = /\x1b\]8;;type:\x07(.*?)\x1b/.exec(motd);
  return {name, title, line, types};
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
<script type="module">import {sky} from './stars.js'; sky(document.querySelector('canvas')).open(); await Promise.all(['400 20px "Plex Mono"', '600 20px Plex'].map(one => document.fonts.load(one))); document.title = 'drawn';</script>`;

/** The window that asks for an invite to the store (`ask_here` in questions.js), which has no scene. */
const INVITE = {name: 'invite', title: 'Ask for an invite', line: 'Keep your desktop for your other devices, sealed so that nobody else reads it. Ask for an invite.', types: 'cosmic store ask'};
const all = [['', {title: said(plain, 'title'), motd: said(plain, 'motd')}], ...SCENES.map(([name, scene]) => ['your/' + name, scene])].map(card).concat(INVITE), looks = ['style.css', 'stars.js'].map(name => fs.readFileSync(web + name));
for (const folder of ['cards', 'your']) fs.mkdirSync(path.join(to, folder), {recursive: true});
for (const one of all) {
  const hash = createHash('sha256').update(picture(one)); for (const look of looks) hash.update(look);
  one.file = `cards/${one.name.replace('/', '-') || 'cosmic'}-${hash.digest('hex').slice(0, 10)}.png`;
}
const lacking = all.filter(({file}) => !fs.existsSync(path.join(to, file)));
if (lacking.length) {
  const {chromium} = createRequire(import.meta.url)('playwright'), browser = await chromium.launch({executablePath: process.env.CHROME});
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
  const text = page.replace('<title>cosmic</title>', () => [`<title>${safe(title)}</title>`, ...tags.map(([kind, what, says]) => `<meta ${kind}="${what}" content="${safe(String(says))}">`)].join('\n'));
  for (const at of name ? [name, name.replace('/', '-')] : ['index']) fs.writeFileSync(path.join(to, `${at}.html`), text);
}
