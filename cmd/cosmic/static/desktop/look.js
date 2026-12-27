// The look of the desktop: the file desktop.css of the person's, laid over style.css. It changes as the file does.
// While the page asks something, or the lock stands before the desktop, the style is off: what is asked is seen as it is.
export const LOOK = 'desktop.css';
/** At this address no style is taken: a way back from one that hides too much. */
export const PLAIN = new URLSearchParams(location.search).has('plain');
const sheet = new CSSStyleSheet();
const asked = new Set();
let off = PLAIN;
document.adoptedStyleSheets = [sheet];

/** Does `work`, after which every color is at once what it is to be: none is on its way. */
function at_once(work) {
  document.body.classList.add('measured');
  try { return work(); } finally { document.body.offsetWidth; document.body.classList.remove('measured'); }
}
const bare = () => { at_once(() => { sheet.disabled = off || asked.size > 0; }); for (const tell of told) tell(); };
/** What is called whenever the look may be another. */
export const told = new Set();
/** Has the style off while `who` asks. */
export const covered = (who, is) => { asked[is ? 'add' : 'delete'](who); bare(); };
/** Whether anyone asks. */
export const asking = () => asked.size > 0;
/** The style that the desktop has of itself. */
export const base = () => [...document.styleSheets].flatMap(({cssRules}) => [...cssRules].filter(rule => !(rule instanceof CSSFontFaceRule)).map(rule => rule.cssText)).join('\n');

/** The variables that the desktop and a page of an agent's are drawn with, as they are now. What could end
 *  a page's <style> is left out, a name too, as an escape in one is read as what it stands for. */
export function variables() {
  const names = new Set([...document.styleSheets, sheet].flatMap(one => [...one.cssRules]).filter(rule => rule.selectorText === ':root').flatMap(rule => [...rule.style]).filter(name => name.startsWith('--') && name !== '--roof'));
  const now = getComputedStyle(document.documentElement);
  // A value may hold a bracket or a quote that is not closed, which would take in what follows it.
  const whole = one => { const sheet = new CSSStyleSheet(); sheet.replaceSync(`:root { ${one} --end: 1; }`); return sheet.cssRules[0]?.style.getPropertyValue('--end').trim() === '1'; };
  return Object.fromEntries([...names].filter(name => /^--[\w-]+$/.test(name)).map(name => [name, now.getPropertyValue(name).trim()]).filter(([name, value]) => value && !value.includes('<') && whole(`${name}: ${value};`)));
}

/** How far apart two colors are to the eye, 1 to 21, or none where one of them is seen through. */
function contrast(...colors) {
  const pen = new OffscreenCanvas(1, 1).getContext('2d', {willReadFrequently: true}), lights = [];
  for (const color of colors) {
    pen.clearRect(0, 0, 1, 1); pen.fillStyle = color; pen.fillRect(0, 0, 1, 1);
    const [r, g, b, a] = pen.getImageData(0, 0, 1, 1).data;
    if (a < 255) return;
    const [x, y, z] = [r, g, b].map(v => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
    lights.push(0.2126 * x + 0.7152 * y + 0.0722 * z);
  }
  return (Math.max(...lights) + 0.05) / (Math.min(...lights) + 0.05);
}
/** Whether a finger finds `node` at one of nine places in it. */
function met(node) {
  const {left, top, width, height} = node.getBoundingClientRect();
  return [.1, .5, .9].some(x => [.1, .5, .9].some(y => node.contains(document.elementFromPoint(left + width * x, top + height * y))));
}
function seen(node) {
  const {left, top, right, bottom, width, height} = node.getBoundingClientRect();
  return node.checkVisibility({opacityProperty: true, visibilityProperty: true}) && width > 60 && height > 20 && right > 30 && bottom > 10 && left < innerWidth - 30 && top < innerHeight - 10;
}

/** Which colors text has on which: also of what no window shows now, such as what the person says in a chat. */
const PAIRS = [['--text', '--paper'], ['--ink', '--pick'], ['--text', '--field'], ['--link', '--paper'], ['--soft', '--bar']];

/** The rules of `sheets` that hold now, those within a layer and within a condition too. */
const holds = sheets => [...sheets].flatMap(({cssRules}) => [...cssRules].flatMap(rule => rule.selectorText ? [rule] : rule.cssRules && (!(rule instanceof CSSMediaRule) || matchMedia(rule.media.mediaText).matches) && !(rule instanceof CSSKeyframesRule) ? holds([rule]) : []));
/** What each selector of `rule` is of: the nodes there are now, and the part of them that is no node, as `::after`. */
const whats = rule => rule.selectorText.split(/,(?![^(]*\))/).map(one => { const [, of, part] = /^(.*?)(::[\w-]+)?$/.exec(one.trim()); let nodes = []; try { nodes = [...document.querySelectorAll(of || '*')]; } catch { /* Not one that is asked of nodes. */ } return {nodes, part}; });
/** The rules of the person's style that do nothing: a line for each. What the desktop's own style says with `!important` in its layer goes before all
 *  of theirs. It says some of that of windows as they stand at the moment, which is left out here. */
function overridden() {
  const own = holds([...document.styleSheets].map(({cssRules}) => ({cssRules: [...cssRules].filter(rule => rule instanceof CSSLayerBlockRule)}))).filter(({selectorText}) => !/:not\(\.(front|typing)/.test(selectorText)).map(rule => ({rule, names: [...rule.style].filter(name => rule.style.getPropertyPriority(name))})).filter(({names}) => names.length);
  return holds([sheet]).flatMap(rule => {
    const at = whats(rule);
    // One that does something at a single node, or may once there is one, is none of them.
    if (!at.every(({nodes}) => nodes.length)) return [];
    const lost = [...rule.style].filter(name => {
      const over = own.filter(({rule: {style}, names}) => names.includes(name) && style.getPropertyValue(name) !== rule.style.getPropertyValue(name)).flatMap(({rule}) => whats(rule));
      return over.length && at.every(({nodes, part}) => nodes.every(node => over.some(one => one.part === part && one.nodes.includes(node))));
    });
    return lost.length ? [`${rule.selectorText.slice(0, 100)}: ${lost.slice(0, 5).join(', ')} ${lost.length > 1 ? 'do' : 'does'} nothing, as the desktop keeps its own there`] : [];
  });
}

/** Lays the style `css` over the desktop. `nodes` are windows that must stay seen: a style that hides one is not taken.
 *  Returns whether it is taken, and what is wrong with it. */
export function dress(css, nodes) {
  const problems = [];
  // Windows that wait for the end of the galaxy count as seen, and no color is on its way.
  document.body.classList.add('measured');
  sheet.disabled = true;
  const were = nodes.filter(seen), found = nodes.filter(met);
  sheet.replaceSync(css); off = PLAIN; sheet.disabled = PLAIN;
  if (css.replace(/\/\*[^]*?\*\//g, '').trim() && !sheet.cssRules.length) problems.push('no rule of it is CSS');
  if (/@import/.test(css)) problems.push('@import is left out: all of the style stands in this one file');
  if (/url\(\s*["']?(?!data:)/.test(css)) problems.push('url() loads nothing here but data: pictures');
  if (were.some(node => !seen(node)) || found.some(node => !met(node))) { off = true; problems.push('not taken, as it hides the main windows'); }
  else for (const node of were) {
    // The button of all windows holds nothing.
    if (!node.lastElementChild) continue;
    const {color} = getComputedStyle(node.lastElementChild), {backgroundColor} = getComputedStyle(node), far = contrast(color, backgroundColor);
    if (far < 4.5) { problems.push(`text is hard to read: ${color} on ${backgroundColor} is ${far.toFixed(1)}:1, and 4.5:1 is the least`); break; }
  }
  if (!off) {
    const now = getComputedStyle(document.documentElement);
    for (const pair of PAIRS) {
      const colors = pair.map(name => now.getPropertyValue(name).trim()), far = colors.every(color => CSS.supports('color', color)) ? contrast(...colors) : undefined;
      if (far < 4.5) problems.push(`text is hard to read: ${pair[0]} on ${pair[1]} is ${far.toFixed(1)}:1, and 4.5:1 is the least`);
    }
  }
  document.body.classList.remove('measured');
  if (!off) problems.push(...overridden().slice(0, 10));
  bare();
  const sky = getComputedStyle(document.body).backgroundColor;
  if (contrast(sky, '#000')) document.querySelector('meta[name=theme-color]').content = sky;
  document.getElementById('sky').dispatchEvent(new Event('look'));
  return {taken: !off || PLAIN, problems};
}
