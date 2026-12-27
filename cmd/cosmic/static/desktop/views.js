// The window of an app that is Teal alone, the file apps/NAME.tl (cosmic/ui.tl). The program runs with an agent's rights. It
// says what the window shows as data, a line of JSON for each view, and hears what the person
// does there. Each part is one of PARTS, which this page makes: no markup, style, address or script of the app's comes here, so
// its window needs no wall as a drawn page does.
import {plainly} from './agent.js';
import {told} from './look.js';
import {ends as follows} from './sight.js';
import {editor} from './highlight.js';
import {Message} from './message.js';
import * as Measure from './measure.js';
import {PHONE} from './phone.js';

const LINE_MOST = 8 << 20, TOLD_MOST = 1 << 20, TEXT_MOST = 2 << 20, KEYS_MOST = 100, ERROR_MOST = 4000, END_MS = 2000, FIRST_MS = 20_000, ANSWER_MS = 1000, FRAME_MS = 16, REST_MS = 150, PARTS_MOST = 20_000, END_PX = 40, SAME_MOST = 1000;
/** How many surfaces an app has, how large one is, and how many pixels of the screen it takes: each holds memory. */
const SURFACES_MOST = 8, SIDE_MOST = 2048, WIDE_MOST = 4096, PIXELS_MOST = 8e6;
let surfaces = 0;
/** The keys that an app hears, and when the last of all was pressed. */
const HEARD = /^(.|Arrow\w+|Enter|Escape|Backspace|Delete|Home|End|Page\w+)$/u;
let typed_at = 0;
addEventListener('keydown', () => { typed_at = performance.now(); }, true);
/** The colors of the desktop that a surface knows by name. */
const COLORS = ['paper', 'bar', 'line', 'ink', 'text', 'soft', 'faint', 'blue', 'link', 'bad', 'star'];
/** How long a window shows the page or the canvas before, while the next one is not painted yet. */
export const HOLD_MS = 2000;
const encoder = new TextEncoder();
const el = (name, ...kids) => { const node = document.createElement(name); node.append(...kids); return node; };
const words = value => typeof value === 'string' ? value : '';
/** Gives `node` what the app says that it holds, once the app has heard all that was done here: until then what is typed goes first. */
const holds = (node, name, value, heard) => { if (heard && node[name] !== value) node[name] = value; };

/** Each part: `make(does)` gives its element, where `does(event, value)` tells the app, and `set` has it show `part`. The parts
 *  within it lie in `kids(node)`, or in it. */
const field = tag => ({
  make: does => {
    const text = el(tag), node = Object.assign(el('label', el('span'), text), {text});
    text.oninput = () => { node.typed = true; does('change', text.value); };
    if (tag === 'input') text.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); if (event.repeat) return; node.typed = false; does('enter', text.value); } };
    return node;
  },
  set: (node, {text, hint, value, takes, focus}, heard) => { const [label, field] = node.children; node.classList.toggle('starts', focus === true); if (tag === 'input') { field.type = ['number', 'date'].includes(takes) ? takes : 'text'; field.step = 'any'; } label.textContent = words(text); field.placeholder = words(hint); field.ariaLabel = words(text) || words(hint); if (heard && field.value !== words(value)) node.typed = false; holds(field, 'value', words(value), heard); },
});
/** Whether `event` types a letter or a sign: one with Option or AltGr is typed too, and one with Ctrl, Command or Alt is not. A space scrolls. */
export function types(event) {
  const {key, ctrlKey, metaKey, altKey} = event;
  return (/^\S$/u.test(key) || key === 'Dead' || key === 'Process') && !metaKey && (event.getModifierState('AltGraph') || (!ctrlKey && !(altKey && /^[a-z0-9]$/i.test(key))));
}
/** Has `node` take what `soon` gives, unless it is told of another meanwhile. */
function shown(node, soon, take, fails = error => { node.textContent = error.message; }) {
  if (!soon) return;
  const mine = node.ready = Promise.resolve(soon).then(got => { if (node.ready === mine) take(got); }).catch(error => { if (node.ready === mine) fails(error); });
}
/** Does `draw`, which has `node` show `now` in place of `was`. Whoever was at the end of a text that grew is at its end again. */
function grows(node, was, now, draw) {
  // A feed follows its end by itself.
  const room = node.closest('.app'); if (!room || node.closest('.ui-feed')) return draw();
  const ends = was === undefined ? node.at_end : !!was && grew(was, now) && (room.ends ?? gap(room) < END_PX);
  draw(); if (ends) room.scrollTop = room.scrollHeight; else room.ends = undefined;
}
/** Whether `now` is `was` with more at its end, and maybe less at its start. */
function grew(was, now) {
  if (now.startsWith(was)) return true;
  const at = was.length < SAME_MOST ? -1 : was.indexOf(now.slice(0, SAME_MOST));
  return at > 0 && now.startsWith(was.slice(at));
}
/** How far the end of what `room` holds is below what is seen. */
const gap = room => room.scrollHeight - room.scrollTop - room.clientHeight;
/** Has `room` know whether its reader is at its end, by where they went last: whoever goes up leaves it at once. */
function ends_known(room) {
  let last = 0;
  room.addEventListener('scroll', () => { const up = room.scrollTop < last; last = room.scrollTop; room.ends = gap(room) < (up ? 2 : END_PX); });
  // Who unfolds something at the end reads that.
  room.addEventListener('toggle', () => { room.ends = undefined; }, true);
}
/** Whether `now` shows what `was` does, by the `markup` that cosmic made of each: a time in it may say another "ago" since. What the person
 *  folded or unfolded there stays so. */
function alike(was, now) {
  const folds = node => node.nodeType === 1 ? [...(node.matches('details') ? [node] : []), ...node.querySelectorAll('details')] : [], all = folds(was);
  folds(now).forEach((fold, i) => { if (all[i]) fold.open = all[i].open; });
  return was.markup === now.markup;
}
/** Draws the Markdown that `node` holds, one text at a time, and the last one at the end. What is as it was before the first change stays, with
 *  what is selected in it. `node.ready` is the text that is drawn now. */
async function pages(node) {
  const draws = async text => {
    const all = await node.tell.brings.markdown(text, to => node.tell(node.does, 'press', to)), old = [...node.childNodes];
    let same = 0; while (same < old.length && same < all.length && alike(old[same], all[same])) same++;
    grows(node, node.shows, text, () => { for (const one of old.slice(same)) one.remove(); node.append(...all.slice(same)); });
  };
  for (let text; text !== node.was;) {
    text = node.was;
    await (node.ready = draws(text).then(() => { node.shows = text; }, error => { if (node.was === text) { node.textContent = error.message; node.shows = undefined; } }));
  }
}
const box = tag => ({make: () => el(tag), set() {}, kids: node => node});
const PARTS = {
  text: {make: () => el('p'), set: (node, {text}) => { node.textContent = words(text); }},
  button: {make: does => { const node = el('button'); let held = false; node.onclick = event => { if (!event.isTrusted && node.closest('.told')) return; node.clicked = event.detail > 0; if (node.clicked || !held) does('press', ''); }; node.onfocus = node.onblur = () => { node.clicked = false; }; node.onkeydown = event => { held = event.repeat; }; return node; }, set: (node, {text, on, off}) => { node.textContent = words(text); node.classList.toggle('main', on === true); node.disabled = off === true; }},
  field: field('input'), long: field('textarea'),
  check: {
    make: does => { const tick = Object.assign(el('input'), {type: 'checkbox'}); tick.onchange = () => does('change', tick.checked ? 'yes' : ''); return el('label', tick, el('span')); },
    set: (node, {text, on}, heard) => { node.lastChild.textContent = words(text); holds(node.firstChild, 'checked', on === true, heard); },
  },
  choice: {
    make: does => { const pick = el('select'); pick.onchange = () => does('change', pick.value); return el('label', el('span'), pick); },
    set: (node, {text, options, value}, heard) => {
      const [label, pick] = node.children, all = Array.isArray(options) ? options.map(words) : [];
      label.textContent = words(text); pick.ariaLabel = words(text);
      if (JSON.stringify([...pick.options].map(one => one.value)) !== JSON.stringify(all)) { const was = pick.value; pick.replaceChildren(...all.map(one => new Option(one))); pick.value = was; }
      holds(pick, 'value', words(value), heard);
    },
  },
  meter: {make: () => el('label', el('span'), el('progress')), set: (node, {text, part}) => { node.firstChild.textContent = words(text); node.lastChild.value = Number(part) || 0; }},
  slider: {
    make: tell => {
      const at = Object.assign(el('input'), {type: 'range', min: 0, max: 1, step: 'any'}), node = el('label', el('span'), at);
      // Where the app has no time for each move, it hears of the last.
      const sends = () => { if (node.waits) { node.waits = false; tell('change', at.value); } };
      const tries = () => { if (node.isConnected && node.tell.busy()) requestAnimationFrame(tries); else sends(); };
      at.oninput = () => { if (!node.waits) { node.waits = true; tries(); } };
      // A press of a button comes after the move before it.
      at.onpointerup = at.onblur = sends;
      return node;
    },
    set: (node, {text, part}, heard) => { node.firstChild.textContent = words(text); const at = node.lastChild; at.ariaLabel = words(text); if (heard && !node.waits) at.value = Number(part) || 0; },
  },
  picture: {make: () => el('img'), set: (node, {text, value}) => { const src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(words(value)); node.alt = words(text); if (node.src !== src) node.src = src; }},
  // What these three show comes a moment later, by `tell.brings` of the page: `ready` is when.
  image: {
    make: () => {
      const [img, wrong] = [Object.assign(el('img'), {className: 'picture'}), Object.assign(el('p'), {className: 'empty'})], bad = is => { wrong.textContent = is ? 'This picture is damaged, or too large to show.' : ''; img.hidden = is; };
      img.onload = () => bad(false); img.onerror = () => bad(true);
      return el('div', img, wrong);
    },
    set: (node, {text, value}) => { const img = node.firstChild; img.alt = words(text); shown(node, node.tell.brings?.image(words(value)), src => { if (img.src !== src) img.src = src; }); },
  },
  code: {make: () => Object.assign(el('pre'), {className: 'text', tabIndex: 0}), set: (node, {text, value, at}) => { node.at_end = at < 0; if (node.textContent !== words(value) || !node.tell.brings) shown(node, node.tell.brings && new Promise((done, fails) => grows(node, node.firstChild ? node.textContent : undefined, words(value), () => node.tell.brings.code(node, words(value), words(text)).then(done, fails))), () => {}, () => { node.textContent = words(value); }); }},
  markdown: {
    make: () => Object.assign(el('div'), {className: 'page'}),
    set: (node, {value, at}) => { node.at_end = at < 0; if (!node.tell.brings || node.was === words(value)) return; node.was = words(value); if (!node.draws) node.draws = pages(node).finally(() => { node.draws = null; }); },
  },
  // The app is told the text once the keys rest, and before it is told of anything else.
  editor: {
    make: does => {
      const {node, text, colors, draw, reveal, finds} = editor('', text => node.tell.brings?.colors(text, node.named)); let late, checks, watched;
      Object.assign(node, {text, draw() { draw(); checks?.tell(node.named); }, moves() { checks?.tell(node.named); }, finds, sends() { clearTimeout(late); if (node.waits) { node.waits = false; does('typed', text.value); } }}); text.maxLength = TEXT_MOST;
      text.addEventListener('input', () => { node.waits = node.typed = true; node.given = undefined; node.tell.typed?.(); clearTimeout(late); late = setTimeout(node.sends, REST_MS); });
      for (const what of ['input', 'pointermove']) text.addEventListener(what, event => { if (checks) return checks[what](node.named, event); watched ??= node.tell.brings?.checks({node, text, colors, reveal}).then(made => { checks = made; if (what === 'input') checks.tell(node.named); }, () => { watched = undefined; }); });
      text.onkeydown = event => { const does_what = event.metaKey || event.ctrlKey ? {s: 'save', Enter: 'run'}[event.key] : null; if (!does_what) return; event.preventDefault(); if (!event.repeat) does(does_what, '', event.isTrusted); };
      text.addEventListener('paste', event => { if (text.value.length + (event.clipboardData?.getData('text/plain').length ?? 0) > TEXT_MOST) { event.preventDefault(); node.tell.says?.('that is too much text for an editor'); } });
      node.addEventListener('fit', reveal);
      return node;
    },
    set: (node, {text, value, on, off, at}, heard) => {
      const field = node.text, first = node.named === undefined, other = !first && node.named !== words(text); node.named = field.dataset.path = field.ariaLabel = words(text); if (other) node.moves(); node.classList.toggle('numbered', on === true); node.classList.toggle('long', off === true); node.classList.toggle('prose', /\.(md|markdown)$/i.test(node.named));
      if (value === undefined || !heard || node.waits || value === node.given) return;
      node.given = words(value); if (field.value === node.given.replaceAll('\r\n', '\n')) return;
      node.typed = false;
      const {selectionStart, selectionEnd, scrollTop} = field; field.value = node.given;
      // `at` counts bytes, and the field makes one of the two that end a line of Windows.
      const from = first && Number(at) ? new TextDecoder().decode(encoder.encode(node.given).subarray(0, Number(at))).replaceAll('\r\n', '\n').length : selectionStart;
      field.setSelectionRange(first ? from : selectionStart, first ? from : selectionEnd); field.scrollTop = scrollTop; node.draw();
    },
  },
  // The program draws on it by itself (surface.js), so another program gets another canvas. The one before is seen until that is painted.
  surface: {
    make: () => el('div'),
    set: (node, {text, height}, heard, room) => {
      if (--room.surfaces < 0) throw new Error(`the app shows more than ${SURFACES_MOST} surfaces`);
      const {tell} = node, tall = Math.min(Math.max(1, Number(height) || 1), SIDE_MOST), name = words(text); node.style.height = tall + 'px'; node.tall = tall;
      if (node.lastChild) node.lastChild.style.touchAction = node.does === undefined ? '' : 'none';
      if (!tell.gives) return;
      if (node.by === tell) { if (node.name !== name) { node.name = node.lastChild.ariaLabel = name; tell.gives({surface: node.surface, name}); } return; }
      node.ends?.();
      const page = Object.assign(el('canvas'), {role: 'img', ariaLabel: name}), id = ++surfaces, waits = []; let was = 0; node.by = tell; node.name = name; node.surface = id;
      const paints = () => { tell.paints.delete(id); page.classList.remove('unseen'); while (page.previousSibling) page.previousSibling.remove(); };
      node.querySelector('.unseen')?.remove(); for (const one of node.children) one.style.pointerEvents = 'none';
      if (node.firstChild) { page.className = 'unseen'; tell.paints.set(id, paints); setTimeout(paints, HOLD_MS); }
      node.append(page);
      if (node.does !== undefined) page.style.touchAction = 'none';
      let canvas = page.transferControlToOffscreen();
      const sends = () => {
        if (node.surface !== id || !page.isConnected || node.does === undefined) { waits.length = 0; return; }
        if (!node.tell.busy()) node.tell(node.does, 'pointer', waits.shift().slice(0, 4).join(' '));
        if (waits.length) requestAnimationFrame(sends);
      };
      const tells = (event, wheel = 0) => {
        // One that another program's stands over hears no more, also of a drag that began on it.
        if (node.surface !== id || node.does === undefined || event.isPrimary === false) return;
        const at = page.getBoundingClientRect(), down = event.buttons && event.type !== 'pointercancel' ? 1 : 0, last = waits.at(-1), now = [event.clientX - at.left, event.clientY - at.top, down, wheel, down !== was];
        was = down;
        // Moves that it has no time for are made one, and where it was pressed or let go is kept.
        if (last && !last[4] && !now[4]) { now[3] += last[3]; waits[waits.length - 1] = now; } else if (waits.push(now) === 1) requestAnimationFrame(sends);
      };
      page.onpointerdown = event => { if (node.does !== undefined) page.setPointerCapture(event.pointerId); tells(event); };
      page.onpointermove = page.onpointerup = page.onpointercancel = event => tells(event);
      page.addEventListener('wheel', event => { if (node.does !== undefined) { event.preventDefault(); tells(event, event.deltaY); } }, {passive: false});
      // It is as wide as its place, which is known once it stands there. One that was removed has no size either.
      const sizes = () => {
        if (!node.isConnected) return node.ends();
        const wide = Math.min(node.clientWidth, WIDE_MOST), look = getComputedStyle(document.documentElement); if (!wide) return;
        page.style.width = wide + 'px';
        tell.gives({surface: id, name: node.name, canvas, wide, tall: node.tall, scale: Math.min(devicePixelRatio, 3, Math.sqrt(PIXELS_MOST / wide / node.tall)), colors: Object.fromEntries(COLORS.map(name => [name, look.getPropertyValue('--' + name).trim()]))}, canvas ? [canvas] : []);
        canvas = null;
      };
      const observer = new ResizeObserver(sizes); told.add(sizes);
      node.ends = () => { observer.disconnect(); told.delete(sizes); tell.gives({surface: id, gone: true}); };
      // By the pixels of the screen it hears of another screen too, where the browser can tell.
      try { observer.observe(node, {box: 'device-pixel-content-box'}); } catch { observer.observe(node); }
    },
  },
  head: {make: () => el('th'), set: (node, {text}) => { node.textContent = words(text); }},
  // The page's own (message.js), which the app only gives a place.
  message: {
    make: () => Object.assign(el('div'), {ends() { this.tell.box?.leaves(this); }}),
    set: (node, part, heard, room) => { if (room.message) throw new Error('the app shows more than one message box'); room.message = true; node.tell.box?.stands(node); },
  },
  row: box('div'), column: box('div'), feed: box('div'), card: box('section'), table: box('table'), line: box('tr'), cell: box('td'),
};

/** Has `at` hold `parts`: an element stays where its part does, which its key or its place tells. `room` counts how many more there may be. */
function fill(at, parts, tell, heard, room) {
  const had = new Map([...at.children].map(node => [node.known, node])), all = new Set(), seen = new Map();
  for (const [i, part] of (Array.isArray(parts) ? parts : []).entries()) {
    const kind = Object.hasOwn(PARTS, part?.kind) ? part.kind : null;
    if (!kind) throw new Error('the app shows a part that this desktop does not know');
    if (--room.left < 0) throw new Error(`the app shows more than ${PARTS_MOST} parts`);
    const name = `${kind} ${part.key === undefined ? i : 'key ' + part.key}`, again = seen.get(name) ?? 0, known = `${again} ${name}`;
    seen.set(name, again + 1);
    const {make, set, kids} = PARTS[kind];
    let node = had.get(known);
    if (!node) { node = make((event, value, trusted) => node.tell(node.does, event, value, trusted)); node.known = known; node.classList.add('ui', 'ui-' + kind); }
    // A part stays where the program that drew it is another now.
    node.does = part.id; node.tell = tell;
    if (part.tone) node.dataset.tone = words(part.tone); else delete node.dataset.tone;
    set(node, part, heard, room);
    if (kids) fill(kids(node), part.kids, tell, heard, room);
    all.add(node);
  }
  for (const node of [...at.children]) if (!all.has(node)) { for (const one of [node, ...node.querySelectorAll('.ui-surface, .ui-message')]) one.ends?.(); node.remove(); }
  let next = at.firstElementChild;
  // One that is where it was is not moved, and one that is keeps its caret where the browser can do that.
  for (const node of all) if (node === next) next = next.nextElementSibling; else if (node.parentNode === at && at.moveBefore) at.moveBefore(node, next); else at.insertBefore(node, next);
}

/** Has the window `w` be the app that is the file `w.file`. `text()` gives the program, `{text, own}`: `own` is one that the desktop has itself, as
 *  there is no such file, and null where it has none either. `hand()` gives what acts for it, and
 *  `opens(hand, one)` opens what it asks for. `w.rest` tells the page that a program of the window's may be ended and started again.
 *  A changed file is run beside the program that the window has, and takes its place once it shows something: until then, and where it does
 *  not work, the window stays as it is, and says why. `begins(settings)` gives those of its settings that it is to begin with, and `chose(name, value)`
 *  is told of each that became another. */
export function runs_app(w, kernel, {text, hand, opens, note, brings, begins, chose}) {
  // `live` is the program that the window shows, `next` the one that is to take its place.
  let made = performance.now();
  let live = null, next = null, turn = 0, first, title = w.name, settings = [], held = null, end_of;
  const top = Object.assign(el('div'), {className: 'app', tabIndex: -1}), bar = Object.assign(el('div'), {className: 'trouble'});
  ends_known(top);
  /** The box of a message, wherever the app has it. `due`: the person writes there next, once the app shows it. */
  const box = w.box = new Message(brings.load, () => w.chat?.notes.length > 0, () => { if (w.chat) brings.boxed(); }); let due = false;
  /** Gives the keys to the app as its window opens: to the field that typing goes to, or to the app that hears keys, where the person types nothing elsewhere. */
  w.has_keys = () => {
    const at = document.activeElement, text = starts();
    if (w.opener || !w.node.classList.contains('front') || at?.value) return;
    if (text) { if (!top.contains(at)) text.focus({preventScroll: true}); } else if (live?.keys && at?.closest('.term')) top.focus({preventScroll: true});
  };
  /** The window of a program that ran before it opens now. Who opens it is known once the call has ended. */
  w.begins = () => { made = performance.now(); setTimeout(w.has_keys, 0); };
  /** Gives the keyboard to that box, or whatever else typing goes to. */
  w.focuses = () => { const text = starts(); if (text) return text.focus({preventScroll: true}); if (live && !w.chat) return; due = !live; if (!PHONE.matches) document.activeElement?.blur(); };
  /** The field that typing goes to, where the app shows one. */
  const starts = () => !top.isConnected ? undefined : box.at ? box.text : top.querySelector('.starts')?.text;
  const has_feed = () => !!top.querySelector('.ui-feed');
  const say = (text, ...more) => { keeps(); if (box.at) box.leaves(box.at); top.replaceChildren(); w.body.replaceChildren(Object.assign(el('p', text), {className: 'empty'}), ...more); };
  /** The text of the editor that is not saved, `{label, value, from, to, top}`: it outlives the program, and the next one is told of it. An app
   *  has one editor at most that keeps its text so, and says by `unsaved` that it is to be kept. */
  let kept = w.draft === undefined ? null : {label: w.path, value: w.draft, from: 0, to: 0, top: 0};
  const area = (at = top) => at.querySelector('.ui-editor textarea');
  const keeps = () => {
    if (!top.isConnected) return kept;
    const text = area();
    return kept = text && w.unsaved ? {label: text.ariaLabel, value: text.value, from: text.selectionStart, to: text.selectionEnd, top: text.scrollTop} : null;
  };
  /** That text, also where no program shows it now. */
  w.unkept = () => keeps()?.value;
  /** Ends `run` once it has done what it heard, so that what it was to keep is kept. */
  const end = run => { if (!run) return; clearInterval(run.timer); run.over = true; run.program.end(); setTimeout(() => run.program.kill(), END_MS); };
  /** Resolves once no program of this window's runs, also of one that was closed, but for those of this window where `others`. */
  const ended = others => Promise.all([...kernel.live].filter(({agent}) => agent?.page?.rest && agent.page.key === w.key && !(others && agent.page === w)).map(({done}) => done));
  /** Ends what runs here, and resolves once that is so, also for a window of this file that was closed. */
  const rest = async () => { turn++; end(next); end(live); live = next = null; box.keeps_caret(); top.inert = true; await ended(false); await kernel.saving; };

  /** Resolves once the app has done all that it was told, and its window shows that. */
  w.settles = async () => { while (live?.owed || live?.draws()) await new Promise(done => setTimeout(done, FRAME_MS)); };
  /** Has the app look now at what it looks at every few seconds. */
  w.ticks = () => { if (live && live.timer !== null) { if (live.owed) live.again = true; else live.send({tick: true}); } };
  /** Runs `code`, whose first view takes the window. `done` is called once it shows something, or has ended. */
  const run = (code, own, mine, done) => {
    const out = new TextDecoder(), wrong = new TextDecoder(), its = hand(), problems = [];
    // `pressed`: the presses that no view has answered yet, each of which may open something.
    const since = performance.now(), asked = [];
    let left = '', errors = '', said = '', count = 0, view = 0, pressed = [], newest = null, drawing = null, last = 0, began = 0;
    // `owed`: the lines that it has not answered, each of which it does with a view.
    const one = {code, problems, owed: 0, files: new Set(), late: null, timer: null, over: false, program: null, waits: [], send(what) { one.owed++; asked.push(performance.now()); one.program.input(encoder.encode(JSON.stringify({view, ...what}) + '\n')); },
      /** Sets its setting `name`, and resolves once it shows a view after that, or has ended. */
      sets(name, value) { if (one.over) return; one.send({setting: name, value}); return new Promise(done => one.waits.push({left: one.owed, done})); }};
    const tell = (node, event, value, trusted = true) => { if (one !== live || node === undefined) return; if (event !== 'typed') for (const text of top.querySelectorAll('.ui-editor')) text.sends(); const text = area(); if (text) w.sends?.(text.value); one.send({node, event, value, count: ++count}); if (/^(press|enter|send|save|run)$/.test(event)) { pressed.push(count); if (trusted) its.pressed = Date.now(); } return count; };
    Object.assign(tell, {brings, box, typed() { w.unsaved = true; w.sure = false; }, says(what) { note(`${title}: ${what}`); w.title(`${title}: ${what}`); }, gives: (...how) => { if (!one.over) one.program.give(...how); }, busy: () => one.owed > 0, paints: new Map()});
    const show = () => {
      drawing = null;
      // What the person did in the version before is done first, and this one is told of the files that it wrote.
      if (one !== live && live && (live.owed > 0 || one.owed > 0 || one.late) && performance.now() - began < ANSWER_MS) { drawing = setTimeout(shows, FRAME_MS); return; }
      last = performance.now(); one.waited ??= last - since;
      const now = JSON.parse(newest), fresh = one !== live; newest = null;
      // One that shows what no window can has no turn.
      if (fresh) {
        if (mine !== turn) return;
        const tried = el('div'); fill(tried, [now.root], () => {}, true, {left: PARTS_MOST, surfaces: SURFACES_MOST}); keeps();
        if (kept && area(tried)?.ariaLabel !== kept.label) throw new Error('It shows no editor for the text that is not saved.');
        end(live); live = one; next = null; w.html = code; w.problems = problems;
      }
      // What was typed in the version before is told to this one, whose parts are where they were.
      const typed = fresh && top.isConnected ? [...top.querySelectorAll('.ui-field, .ui-long')].filter(node => node.typed).map(node => [node, node.text.value, node.text.ariaLabel]) : [];
      const fed = has_feed();
      fill(top, [now.root], tell, now.count === count, {left: PARTS_MOST, surfaces: SURFACES_MOST});
      if (has_feed()) {
        end_of ??= follows(top, has_feed);
        if (held !== top.firstElementChild) end_of.watch(held = top.firstElementChild);
        if (!fed) end_of.down();
      }
      if (now.count === count && ![...top.querySelectorAll('.ui-editor')].some(text => text.waits)) w.unsaved = now.unsaved === true;
      view = now.view; top.inert = false; pressed = pressed.filter(at => at > now.count);
      if (!w.unsaved) w.sure = false;
      for (const [node, value, label] of typed) if (node.isConnected && node.text.ariaLabel === label && node.text.value !== value) { node.text.value = value; node.typed = true; tell(node.does, 'change', value); }
      if (fresh && kept) {
        const {value, from, to, top: scrolled} = kept, text = area(), node = text.parentNode; kept = null;
        if (text.value !== value) { text.value = value; text.setSelectionRange(from, to); node.typed = true; node.given = undefined; node.draw(); tell.typed(); tell(node.does, 'typed', value); }
        text.scrollTop = scrolled;
      }
      title = w.name = plainly(words(now.title)).slice(0, 100) || title;
      // It says there that a change is not saved, until it is.
      if (!w.sure) w.title(title);
      if (!top.isConnected) w.body.replaceChildren(top); else if (fresh) bar.remove();
      box.heard(tell, now.count); box.shown();
      if (due) { due = false; if (w.node.classList.contains('front') && !document.activeElement?.value) starts()?.focus({preventScroll: true}); }
      // Whoever typed `open NAME` plays with the next key.
      const begins_so = (now.keys === true && !one.keys) || (starts() && !one.starts);
      one.keys = now.keys === true; one.starts = !!starts();
      if (begins_so && typed_at < made) w.has_keys();
      const answered = one.waits.filter(ask => ask.left <= 0); one.waits = one.waits.filter(ask => ask.left > 0);
      const were = settings; settings = Array.isArray(now.settings) ? now.settings : [];
      // It begins with what it had, or with the person's defaults. What is another later, also by a button of its own, is kept.
      const begun = fresh && settings.length ? begins(settings).then(all => one === live && Promise.all(all.map(({name, value}) => one.sets(name, value)))).catch(error => note(`${title}: ${error.message}`)) : null;
      if (!fresh) for (const {name, value} of settings) if (were.some(one => one.name === name && one.value !== value)) chose(name, value);
      for (const {done} of answered) done();
      Measure.felt('draw', w.file, performance.now() - last);
      if (fresh) Measure.event('app', w.file, w.ms = Math.round(one.waited));
      // Nobody sees it in a tab that is hidden, and one that is still at work is told no more.
      if (now.follows !== undefined) listens(words(now.follows));
      if (now.every && one.timer === null) one.timer = setInterval(() => { if (!document.hidden && !one.owed) one.send({tick: true}); }, Math.min(Math.max(1, Number(now.every) || 60) * 1000, 2 ** 31 - 1));
      if (begun) begun.then(done); else done();
    };
    const fails = why => { errors = why; one.program.kill(1); };
    const shows = () => { drawing = null; if (one.over) return; try { show(); } catch (error) { fails(error.message); } };
    one.program = kernel.start([...(own ? ['-e', code] : [w.file]), ...(w.path === undefined ? [] : [w.path])], {called: w.file, agent: its, inside: true, env: {HOME: '/home/tab', COSMIC_WINDOW: '1', ...(w.id ? {WINDOWID: w.id} : {})}, paints: id => tell.paints.get(id)?.(), out: (bytes, fd) => {
      if (fd === 2) {
        const more = wrong.decode(bytes, {stream: true}), lines = (said + more).split('\n');
        errors = (errors + more).slice(-ERROR_MOST); said = lines.pop().slice(-ERROR_MOST);
        // A write that was refused is told here too, where the app itself knows nothing of it.
        for (const line of lines) { note(`${title}: ${line.slice(0, 500)}`); if (problems.length < 20 && !line.startsWith('what was there before stays')) problems.push(line.slice(0, 500)); }
        return;
      }
      const lines = (left + out.decode(bytes, {stream: true})).split('\n'); left = lines.pop();
      // One that another took the place of still does what it heard.
      if (one.over) { for (const line of lines) if (line.includes('"root":')) try { box.heard(tell, JSON.parse(line).count); } catch {} return; }
      if (left.length > LINE_MOST) return fails('a view of the app has more than 8 MB');
      for (const line of lines) if (line.startsWith('{') && line.includes('"root":')) {
        // The first is known as `app`.
        const sent = asked.shift();
        if (began && sent) Measure.felt('view', w.file, performance.now() - sent);
        if (!newest) began ||= performance.now();
        newest = line; one.owed--; tells_lines(); for (const ask of one.waits) ask.left--;
        if (one.again && !one.owed) { one.again = false; one.send({tick: true}); }
        // Each view may be passed over but for what it opens, once for a press, and no more than a few.
        if (pressed.length && line.includes('"open":')) try { const now = JSON.parse(line); if (now.open && now.count >= pressed[0]) { pressed = pressed.filter(at => at > now.count); for (const what of now.open.slice(0, 5)) Promise.resolve(opens(its, what)).catch(error => note(`${title}: ${error.message}`)); } } catch {}
        // What it prints for itself is no view.
      } else if (line) note(`${title}: ${line.slice(0, 500)}`);
      if (newest && drawing === null) { const soon = FRAME_MS - (performance.now() - last); if (soon <= 0) shows(); else drawing = setTimeout(shows, soon); }
    }});
    one.draws = () => newest !== null;
    // What it follows, a line at a time: what came while it was at work is told at once.
    const heard = []; let stop = null;
    const tells_lines = () => {
      if (one.over || one.owed || !heard.length) return;
      let room = TOLD_MOST, most = 0; while (most < heard.length && (room -= heard[most].length) >= 0) most++;
      one.send({lines: heard.splice(0, Math.max(1, most))});
    };
    const listens = path => { stop ??= Promise.resolve(brings.follows(path, its, text => { heard.push(...text.split('\n').filter(Boolean)); tells_lines(); })).catch(error => { note(`${title}: ${error.message}`); return () => {}; }); };
    one.send({});
    // Where cosmic itself is still to load, a first view takes its time.
    if (live) setTimeout(() => { if (one === next) { next = null; end(one); over('It showed nothing in 20 seconds.'); done(); } }, FIRST_MS);
    one.program.done.then(status => {
      its.end(); box.ends(tell); stop?.then(ends => ends()); for (const {done} of one.waits) done(); clearTimeout(drawing); clearTimeout(one.late); clearInterval(one.timer); done();
      if (one.over) return;
      one.over = true;
      const why = errors.trim();
      if (one === next) next = null;
      if (one === live) { live = null; over(status ? 'The app has ended, as something went wrong.' : 'The app has ended.', why); }
      else if (mine === turn) over(status ? 'The app does not work.' : 'The app has ended.', why);
    });
    return one;
  };
  /** Says why there is no app, or, above the one that there is, why it is not the one that its file has now. */
  const over = (text, more = '') => {
    w.problems = [text, ...(more ? [more] : [])];
    if (!live) { due = false; say(text, Object.assign(el('pre', more), {className: 'wrong'}), Object.assign(el('button', 'Start again'), {className: 'main', onclick: () => start()})); if (kept) w.body.append(Object.assign(el('textarea', kept.value), {readOnly: true, ariaLabel: 'What is not saved'})); return; }
    bar.replaceChildren(el('p', `${w.file} has changed, but this is still the app as it was before. ${text}`), Object.assign(el('pre', more), {className: 'wrong'})); w.body.prepend(bar);
  };
  const start = async () => {
    const mine = ++turn; let done;
    end(next); next = null;
    first = new Promise(ok => { done = ok; });
    if (!live) { w.problems = []; if (!top.isConnected) say('Starting…'); }
    try {
      await ended(true);
      const now = await text();
      if (mine !== turn) return;
      if (!now) { end(live); live = null; return over('The file of this app is gone.'); }
      // It is again what it was before a change that did not work.
      if (live?.code === now.text) { bar.remove(); w.problems = live.problems; return; }
      next = run(now.text, now.own, mine, done); done = null;
    } catch (error) { if (mine === turn) over(error.message); } finally { done?.(); }
  };
  if (w.app) w.kind = () => 'app';
  const answers = work => Promise.race([work, new Promise((done, fail) => setTimeout(fail, FIRST_MS, new Error('the app does not answer')))]);
  w.settings = async () => { await answers(first); return live ? settings.map(({name, value, choices, least, most}) => ({name, value, choices, least, most, change: value => answers(live?.sets(name, value))})) : []; };
  // One that is folded away on a phone has no text as it is seen.
  w.says = async () => { await Promise.all([...top.querySelectorAll('.ui')].map(node => node.ready)); return {text: w.body.innerText || w.body.textContent}; };
  /** Gives a letter that no field has to the field that typing goes to, or tells the app the key of `event`, where it takes keys: whether it did. One that is held is told as the app has time for it. */
  w.takes_key = event => {
    const {key, repeat, target} = event;
    // What is typed before the box is there goes into it.
    if (due && !event.isComposing && !event.ctrlKey && !event.metaKey && target === document.body && !document.querySelector('dialog:modal') && box.types(key)) return true;
    if (!live || event.isComposing || target.closest?.('input, textarea, select') || document.querySelector('dialog:modal')) return false;
    // The field has the caret before the letter comes, so the browser puts it there.
    if (starts() && !top.inert && types(event)) { starts().focus({preventScroll: true}); return false; }
    if (!live.keys || !HEARD.test(key) || event.ctrlKey || event.altKey || event.metaKey) return false;
    // A button that was reached by keys is pressed by them, and one that was clicked is not.
    if ((key === 'Enter' || key === ' ') && target.closest?.('button') && !target.clicked) return false;
    if (live.owed < (repeat ? 1 : KEYS_MOST)) live.send({key});
    return true;
  };
  /** Tells it that `from` changed the file `path`. Many that change at once are told at once. */
  w.follows = (path, from) => {
    if (path !== w.file) for (const one of [live, next]) if (one && one.program !== from) { one.files.add(path); one.late ??= setTimeout(() => { one.late = null; if (!one.over) one.send({files: [...one.files]}); one.files.clear(); }, 50); }
  };
  /** Resolves once it shows something, or has ended. */
  w.check = async () => {
    const over = new Promise(done => setTimeout(done, FIRST_MS, true));
    // Another start may take the place of the one that was waited for.
    for (let seen; seen !== first;) { seen = first; if (await Promise.race([seen, over])) return [...w.problems, 'it has not shown anything yet']; }
    // A game whose lower end is out of sight cannot be played.
    const one = top.querySelector('.ui-surface');
    // What went wrong, and a keyboard of the screen, take room for a while alone.
    if (!one || bar.isConnected || document.body.classList.contains('typing')) return w.problems;
    // The desktop may be made larger, as while the person draws.
    const box = top.getBoundingClientRect(), over_by = Math.round((one.getBoundingClientRect().bottom - box.top) * top.offsetHeight / box.height + top.scrollTop - top.clientHeight);
    return over_by > 0 ? [...w.problems, `the surface ${JSON.stringify(one.name)} is ${one.tall} high, and its last ${over_by} pixels are out of sight: give it a smaller height${PHONE.matches ? '' : ', or open the window with a larger one'}`] : w.problems;
  };
  Object.assign(w, {rest, draws: start, gone() { box.drop(); return rest(); }});
  start();
}
