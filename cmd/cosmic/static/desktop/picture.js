// A picture of what a page shows now, for an agent: the page's own copy, drawn by the browser as an image. The page of a file
// or of an agent makes one of itself, in its frame (frame.html), and the desktop one of a window, or of all of them, with what the pen drew over them.
import {bare, barred} from './terminal.js';

/** Draws the page as a data: address. `change(copy, twin)` may change the copy first, where `twin(node)` is what stands there for a node of the page, and `cut` is the part that is wanted.
 *  It stands on nothing outside of it, as its text also goes into the frame of a page, which has no other code of ours. */
export async function imaged({change = () => {}, cut} = {}) {
  const PICTURE_MOST = 360_000, root = document.documentElement, {clientWidth: width, clientHeight: height} = root, copy = root.cloneNode(true);
  const [from, to] = [root, copy].map(node => [...node.querySelectorAll('*')]), twins = new Map(from.map((node, i) => [node, to[i]]));
  const drawn = (node, wide, high) => { const canvas = document.createElement('canvas'); canvas.width = wide; canvas.height = high; canvas.getContext('2d').drawImage(node, 0, 0, wide, high); return canvas.toDataURL(); };
  // What a page holds beside its markup: what is drawn, typed, chosen and scrolled to.
  const as_image = (i, src) => { const image = document.createElement('img'), {width, height} = getComputedStyle(from[i]); for (const {name, value} of from[i].attributes) if (!/^(src|srcset|width|height)$/.test(name)) image.setAttribute(name, value); image.src = src; image.style.width = width; image.style.height = height; to[i].replaceWith(image); twins.set(from[i], image); };
  from.forEach((node, i) => {
    const twin = to[i];
    try {
      if (node instanceof HTMLCanvasElement) { if (node.width && node.height) as_image(i, node.toDataURL()); }
      else if (node instanceof HTMLImageElement) { if (/^blob:/.test(node.currentSrc) && node.naturalWidth) as_image(i, drawn(node, node.naturalWidth, node.naturalHeight)); }
      else if (node instanceof HTMLVideoElement) { if (node.videoWidth) as_image(i, drawn(node, node.videoWidth, node.videoHeight)); }
      else if (node instanceof HTMLInputElement) { if (/^(checkbox|radio)$/.test(node.type)) twin.toggleAttribute('checked', node.checked); else twin.setAttribute('value', node.value); }
      else if (node instanceof HTMLTextAreaElement) twin.textContent = node.value;
      else if (node instanceof HTMLOptionElement) twin.toggleAttribute('selected', node.selected);
    } catch { /* It stays out of the picture. */ }
    if (node !== document.body && (node.scrollTop || node.scrollLeft) && !(node instanceof HTMLTextAreaElement)) {
      // Text alone moves in a part of its own.
      if ([...twin.childNodes].some(child => child.nodeType === 3 && child.data.trim())) { const part = document.createElement('div'); part.append(...twin.childNodes); twin.append(part); }
      for (const child of twin.children) child.style.translate = `${-node.scrollLeft}px ${-node.scrollTop}px`;
    }
  });
  await change(copy, node => twins.get(node));
  for (const gone of copy.querySelectorAll('script, noscript, template')) gone.remove();
  const {scrollX, scrollY} = window, body = copy.querySelector('body'), of = node => getComputedStyle(node).backgroundColor, none = 'rgba(0, 0, 0, 0)';
  // Not `translate`, which would take what is fixed with it.
  copy.style.cssText += `; display: block; position: relative; left: ${-scrollX}px; top: ${-scrollY}px; width: ${width}px; min-height: ${height}px;`;
  if (body) body.style.minHeight = getComputedStyle(document.body).minHeight;
  // No text of the page's may end the image's markup: the serializer writes it as XML, where a control character has no place.
  const markup = new XMLSerializer().serializeToString(copy).replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]/g, ''), image = new Image();
  image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}"><foreignObject width="100%" height="100%">${markup}</foreignObject></svg>`);
  await image.decode();
  const {x, y, width: wide, height: high} = cut ?? {x: 0, y: 0, width, height};
  for (let scale = 1; scale > .1; scale *= .75) {
    const canvas = document.createElement('canvas'), sheet = canvas.getContext('2d');
    canvas.width = Math.max(1, wide * scale); canvas.height = Math.max(1, high * scale);
    sheet.fillStyle = [document.body, root].map(node => node ? of(node) : none).find(one => one !== none) ?? '#fff';
    sheet.fillRect(0, 0, canvas.width, canvas.height); sheet.drawImage(image, -x * scale, -y * scale, width * scale, height * scale);
    const url = [canvas.toDataURL('image/png'), canvas.toDataURL('image/jpeg', .85)].find(one => one.length <= PICTURE_MOST);
    if (url) return url;
  }
  throw new Error('the picture is too large');
}

const data_of = async url => { const blob = await (await fetch(url)).blob(); return new Promise((done, fail) => { const reader = new FileReader(); reader.onload = () => done(reader.result); reader.onerror = () => fail(reader.error); reader.readAsDataURL(blob); }); };
/** The styles of the page as one text, with its letters in it: an image loads nothing. */
async function styles() {
  // The text of a linked sheet is its file: a rule that is read back loses a `font` that has a variable in it.
  const texts = await Promise.all([...document.styleSheets, ...document.adoptedStyleSheets].filter(sheet => !sheet.disabled).map(async sheet => {
    if (!sheet.href) return [...sheet.cssRules].map(rule => rule.cssText).join('\n');
    let css = await (await fetch(sheet.href)).text();
    for (const url of new Set([...css.matchAll(/url\("?((?!data:|#)[^")]+)"?\)/g)].map(([, url]) => url))) css = css.replaceAll(`(${url})`, `(${await data_of(new URL(url, sheet.href))})`);
    return css;
  }));
  // It shows the first moment of what moves, and bars that the page may not show.
  return texts.join('\n') + '\n*, ::before, ::after { animation: none !important; transition: none !important; scrollbar-width: none !important; }';
}
/** Leaves what looks like a key out of the text in `copy`. */
function masked(copy) {
  const walk = document.createTreeWalker(copy, NodeFilter.SHOW_TEXT), blocks = new Map();
  while (walk.nextNode()) { const node = walk.currentNode, block = node.parentElement.closest('div, p, li, td, pre, h1, h2, h3') ?? node.parentElement; if (!blocks.has(block)) blocks.set(block, []); blocks.get(block).push(node); }
  for (const nodes of blocks.values()) for (const [node, parts] of barred(nodes)) for (const [from, to] of parts.reverse()) node.data = node.data.slice(0, from) + '…' + node.data.slice(to);
  for (const node of copy.querySelectorAll('input[value]')) node.setAttribute('value', node.type === 'password' ? '' : bare(node.getAttribute('value')));
}

/** A picture of the window `w` of `all`, without its title bar, or of the whole desktop. No dialog is in one, as it may show a key, nor the pen. What looks like a key is left out of all but such a page. */
export async function pictured(all, w) {
  // The page of a file or of an agent gives its own picture, and that of a site none.
  const seen = w ? [w] : all, inner = new Map(await Promise.all(seen.flatMap(one => [...one.node.querySelectorAll('iframe')].filter(frame => frame.checkVisibility()).map(async frame => {
    try { const {type, body} = await one.pictured(); return [frame, `data:${type};base64,${body}`]; } catch { return [frame, null]; }
  }))));
  const css = await styles(), desk = document.getElementById('desk');
  // Where the window is when the desktop is not made larger, as it may be while the person draws.
  const at = desk.getBoundingClientRect(), of = w?.body.getBoundingClientRect(), zoom = at.width / desk.offsetWidth;
  const box = w && {x: desk.offsetLeft + (of.x - at.x) / zoom, y: desk.offsetTop + (of.y - at.y) / zoom, width: w.body.clientWidth, height: w.body.clientHeight};
  const url = await imaged({cut: box, change: (copy, twin) => {
    for (const gone of copy.querySelectorAll('link, title, meta, dialog, [popover], #ask, #pen, #gate, #loading, #selected')) gone.remove();
    twin(desk).style.transform = '';
    if (w) { for (const one of all) if (one !== w) twin(one.node)?.remove(); copy.querySelector('#working')?.remove(); twin(w.node).classList.add('front'); }
    for (const frame of copy.querySelectorAll('iframe')) {
      const [, src] = [...inner].find(([node]) => twin(node) === frame) ?? [], stand = document.createElement(src ? 'img' : 'p');
      if (src) stand.src = src; else stand.textContent = '(a page that gives no picture: the body of its window tells what it says)';
      stand.className = frame.className; stand.style.cssText = frame.style.cssText + '; flex: 1; width: 100%; min-height: 0;'; frame.replaceWith(stand);
    }
    masked(copy);
    const style = document.createElement('style'); style.textContent = css; copy.querySelector('head').append(style);
  }});
  const [, type, body] = /^data:(image\/(?:png|jpeg));base64,(.*)$/.exec(url);
  return {type, body};
}
