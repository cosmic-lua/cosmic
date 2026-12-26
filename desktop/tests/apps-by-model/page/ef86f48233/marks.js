// The pen: what the person draws or writes over a window, or over the whole desktop. A mark on a window goes where it goes, and one
// on its text scrolls with that. All are one file, marks.svg, which says in words what each is on (cmd/cosmic/tabos/marks.tl): an
// agent reads it, and what it or a program writes there shows here. Without the file there are no marks.
import {bare, barred} from './terminal.js';

export const FILE = 'marks.svg';
/** A point of the pen is this far from the last, a word this far from a mark may be what it is about, a line beside a text is about so much of it, a finger is so wide, and a line ends so little outside of its window, in pixels. */
const STEP = 2, AROUND = 70, LINE = 600, FINGER = 9, EDGE = 20, SAMPLES = 60, ZOOM_MOST = 6, WORDS_MOST = 400, UNDO_MOST = 50, TRIES = 5;
const SCROLLS = '.term, .text, .page, .talk, .guide, .app:not(:has(.ui-editor)), .out, textarea';
const drawn = (name, attributes = {}, ...parts) => { const node = document.createElementNS('http://www.w3.org/2000/svg', name); for (const key in attributes) node.setAttribute(key, attributes[key]); node.append(...parts); return node; };
const made = (name, more, ...parts) => { const node = Object.assign(document.createElement(name), more); node.append(...parts); return node; };
const holds = (box, x, y) => x >= box.left && x <= box.right && y >= box.top && y <= box.bottom;
const meets = (one, other) => one.left <= other.right && one.right >= other.left && one.top <= other.bottom && one.bottom >= other.top;

/** Points of `line` that are equally far apart, however fast it was drawn. */
function evenly(line) {
  const far = [0];
  for (let i = 1; i < line.length; i++) far.push(far[i - 1] + Math.hypot(line[i][0] - line[i - 1][0], line[i][1] - line[i - 1][1]));
  return Array.from({length: SAMPLES}, (_, k) => {
    const at = far.at(-1) * k / (SAMPLES - 1), i = Math.max(1, far.findIndex(one => one >= at)), [x, y] = line[i - 1], [to_x, to_y] = line[i] ?? line[i - 1], part = (at - far[i - 1]) / (far[i] - far[i - 1] || 1);
    return line.length > 1 ? [x + (to_x - x) * part, y + (to_y - y) * part] : line[0];
  });
}
/** What scrolls in the window `w`: its text. */
const scroller = w => [...w.body.querySelectorAll(SCROLLS)].find(node => node.checkVisibility()) ?? w.body;

/** `page` has `desk`, the node with the windows; `windows()`, the one in front first; `title(w)`; `read()` and
 *  `write(text)`, for the file; `cosmic(ask)`, the marks that come of it; `ask(words)`, which takes them to the agent; and `note(text)`. */
export function marking(page) {
  const {desk} = page, over = drawn('svg', {id: 'marks', 'aria-hidden': 'true'});
  const wrong = made('p', {role: 'alert'});
  /** How large the desktop is shown while the person draws, and where. All places of the browser are in that, and all of the file are not. */
  let zoom = 1, moved = {x: 0, y: 0};
  /** How wide a line is, and how high letters are: finer where the person came nearer to draw. */
  const thick = () => Math.max(1, 3 / zoom), high = () => Math.max(11, 18 / zoom);
  /** The left upper corner of what a mark on `node`, a window or the desktop, is placed by. */
  const corner = node => { const {left, top} = node.getBoundingClientRect(); return {x: left + node.clientLeft * zoom, y: top + node.clientTop * zoom}; };
  let marks = [], text = '', undo = [], turn = Promise.resolve();
  desk.append(over);

  // --- what is seen -----------------------------------------------------------------------------
  const of = w => marks.filter(mark => w ? mark.window === String(w.id) : mark.window === undefined);
  const shape = ({name, attributes, text}) => drawn(name, attributes, ...(text === undefined ? [] : [text]));
  const group = mark => drawn('g', {'data-mark': marks.indexOf(mark) + 1, ...(mark.window === undefined ? {transform: `translate(${mark.x} ${mark.y})`} : {})}, ...mark.shapes.map(shape));
  /** Has the marks on the text of `w` be where the text is. In a terminal they lie in what scrolls, so the browser moves both as one; the text of
   *  another window is made anew by others, or is a field, so there they lie over it, and are moved after it. */
  function place(w) {
    const inner = w.node.querySelector('.marks .on-text');
    if (!inner) return;
    const at = scroller(w), box = at.getBoundingClientRect(), from = corner(w.node), x = (box.left - from.x) / zoom, y = (box.top - from.y) / zoom, layer = inner.parentNode;
    if (layer.parentNode === at) {
      // As high as the text, and no higher: a mark gives a terminal nothing more to scroll.
      layer.style.height = 0; layer.style.height = at.scrollHeight + 'px';
      for (const node of inner.children) node.setAttribute('transform', `translate(${node.scrolled.left - x} ${node.scrolled.top - y})`);
      return;
    }
    for (const [name, value] of Object.entries({x, y, width: box.width / zoom, height: box.height / zoom})) inner.setAttribute(name, value);
    for (const node of inner.children) node.setAttribute('transform', `translate(${node.scrolled.left - at.scrollLeft - x} ${node.scrolled.top - at.scrollTop - y})`);
  }
  const sizes = new ResizeObserver(all => { for (const w of page.windows()) if (all.some(({target}) => w.node.contains(target))) place(w); });
  function draw() {
    over.replaceChildren(...of(null).map(group));
    for (const w of page.windows()) {
      const mine = of(w), at = scroller(w), term = at.matches('.term');
      for (const old of w.node.querySelectorAll('.marks')) old.remove();
      if (!mine.length) { sizes.unobserve(w.node); if (term) sizes.unobserve(at.firstChild); continue; }
      const on_text = mine.filter(({left}) => left !== undefined).map(mark => Object.assign(group(mark), {scrolled: mark}));
      const layer = (...parts) => drawn('svg', {class: 'marks', 'aria-hidden': 'true'}, ...parts), still = mine.filter(({left}) => left === undefined).map(group), text = drawn('svg', {class: 'on-text'}, ...on_text);
      if (term) { w.node.append(layer(...still)); at.append(layer(text)); sizes.observe(at.firstChild); } else w.node.append(layer(...still, text));
      place(w); sizes.observe(w.node);
    }
  }
  desk.addEventListener('scroll', event => { const w = marks.length && !event.target.matches?.('.term') && page.windows().find(w => w.node.contains(event.target)); if (w) place(w); }, {capture: true, passive: true});
  new MutationObserver(() => { if (marks.length) draw(); }).observe(desk, {childList: true});

  /** Does `work` after what goes on, and says what fails. */
  const next = work => turn = turn.then(work).then(() => { wrong.textContent = ''; }, error => page.note(wrong.textContent = `${FILE}: ${error.message}`));
  const shows = async now => { ({marks} = await page.cosmic({text: now}).catch(error => { throw new Error(`${error.message}. Clear starts it anew.`); })); text = now; draw(); };
  /** The file may be another now: what was drawn before that is not undone. */
  const fresh = () => next(async () => { const now = await page.read(); if (now !== text) { undo = []; await shows(now); } });
  const keeps = async now => { undo.push(text); undo.splice(0, undo.length - UNDO_MOST); await page.write(now); await shows(now); };
  /** Changes the file by what `of(now)` asks for, and anew where another wrote it meanwhile. */
  const change = of => next(async () => {
    for (let i = 0; i < TRIES; i++) {
      const now = await page.read();
      if (now !== text) { undo = []; await shows(now); }
      const ask = of();
      if (!ask) return;
      const got = await page.cosmic({text: now, ...ask});
      if (await page.read() === now) return keeps(got.text);
    }
    throw new Error('another program writes it all the time');
  });

  // --- what a mark is on ------------------------------------------------------------------------
  const under = (x, y) => { const node = document.elementsFromPoint(x, y).find(node => node.closest('.window'))?.closest('.window'); return page.windows().find(w => w.node === node); };
  /** The words that are seen in `box`, in the windows `all`, with their places from `from`. */
  function words(box, all, from) {
    const out = [], safe = new Map();
    // What looks like a key is left out, by the block of text that it stands in.
    const hidden = node => {
      if (!safe.has(node)) { const inner = document.createTreeWalker(node.parentElement.closest('.colors > div, p, li, td, .part, pre, div') ?? node.parentElement, NodeFilter.SHOW_TEXT), nodes = []; while (inner.nextNode()) nodes.push(inner.currentNode); for (const [one, parts] of barred(nodes)) safe.set(one, parts); }
      return safe.get(node);
    };
    for (const w of all) {
      const seen = scroller(w).getBoundingClientRect(), title = page.title(w);
      const walk = node => {
        if (out.length >= WORDS_MOST) return;
        if (node.nodeType === 1) { if (node.localName !== 'svg' && meets(node.getBoundingClientRect(), box)) for (const one of node.childNodes) walk(one); return; }
        if (node.nodeType !== 3 || !node.data.trim()) return;
        const range = document.createRange(), keys = hidden(node), row = node.parentElement.closest('.editor .colors > div'), line = row ? [...row.parentNode.children].indexOf(row) + 1 : undefined;
        for (const {0: word, index} of node.data.matchAll(/\S+/g)) {
          range.setStart(node, index); range.setEnd(node, index + word.length);
          const at = range.getBoundingClientRect(), x = at.left + at.width / 2, y = at.top + at.height / 2;
          if (!at.width || !meets(at, box) || !holds(seen, x, y) || under(x, y) !== w) continue;
          out.push({text: keys.some(([from, to]) => from < index + word.length && to > index) ? '…' : word, x: (at.left - from.x) / zoom, y: (at.top - from.y) / zoom, width: at.width / zoom, height: at.height / zoom, window: String(w.id), title, ...(line ? {line} : {})});
          if (out.length >= WORDS_MOST) return;
        }
      };
      walk(w.body);
    }
    return out;
  }
  /** What to add for the line of the pen, or with `high`, that of its letters, for a note that begins there. */
  function placed(line, high) {
    const xs = line.map(([x]) => x), ys = line.map(([, y]) => y), box = {left: Math.min(...xs), right: Math.max(...xs), top: Math.min(...ys), bottom: Math.max(...ys)}, middle = [(box.left + box.right) / 2, (box.top + box.bottom) / 2], edge = EDGE * zoom, around = AROUND * zoom, long = LINE * zoom, on_file = value => Math.round(value / zoom * 10) / 10;
    // It is on a window that nearly all of it is seen on, with both ends, and on its text where its middle is.
    const first = under(...middle) ?? under(...line[0]), near_by = first?.node.getBoundingClientRect(), on = ([x, y]) => under(x, y) === first;
    const ends = [line[0], line.at(-1)].every(([x, y]) => on([x, y]) || (first && !under(x, y) && holds({left: near_by.left - edge, right: near_by.right + edge, top: near_by.top - edge, bottom: near_by.bottom + edge}, x, y)));
    const w = first && ends && evenly(line).filter(on).length > .85 * SAMPLES ? first : null;
    const from = corner(w?.node ?? desk), base = corner(desk), at = w && scroller(w), wide = high || box.bottom - box.top > 4 * (box.right - box.left), near = {left: box.left - (high ? long : around), right: box.right + (wide ? long : around), top: box.top - around, bottom: box.bottom + around};
    return {
      ...(w ? {window: String(w.id), title: page.title(w)} : {}), x: on_file(from.x - base.x), y: on_file(from.y - base.y), size: high ?? thick(),
      ...(at && holds(at.getBoundingClientRect(), ...middle) ? {left: Math.round(at.scrollLeft), top: Math.round(at.scrollTop)} : {}),
      points: line.flatMap(([x, y]) => [on_file(x - from.x), on_file(y - from.y)]), words: words(near, w ? [w] : page.windows(), from),
    };
  }

  // --- the sheet that the person draws on, and its buttons --------------------------------------
  let tool = 'Pen', line = null, hand = null;
  const live = drawn('path', {stroke: '#ffde80', fill: 'none', 'stroke-width': 3, 'stroke-linecap': 'round', 'stroke-linejoin': 'round'}), sheet = drawn('svg', {}, live);
  const tools = ['Pen', 'Text', 'Erase'].map(name => made('button', {textContent: name, onclick: () => pick(name)}));
  const ask = async () => {
    await turn;
    const open = page.windows().map(w => String(w.id)), said = marks.filter(({window}) => window === undefined || open.includes(window)).map(({says}) => `- ${bare(says ?? 'a drawing')}`);
    if (!said.length) return;
    ends(); page.ask(said.join('\n'));
  };
  const bar = made('div', {className: 'pens', role: 'toolbar', ariaLabel: 'Pen'}, ...tools, made('i'),
    made('button', {textContent: 'Undo', onclick: () => next(async () => { if (undo.length && await page.read() === text) { const was = undo.pop(); await page.write(was); await shows(was); } })}),
    made('button', {textContent: 'Clear', onclick: () => next(async () => { live.removeAttribute('d'); text = await page.read(); if (text) await keeps(''); })}), made('i'),
    made('button', {textContent: 'Ask', title: 'Tell the agent what you marked', onclick: ask}), made('button', {className: 'main', textContent: 'Done', onclick: () => ends()}));
  // --- nearer and farther -----------------------------------------------------------------------
  const whole = made('button', {className: 'whole', title: 'Back to 100%', hidden: true, onclick: () => nearer(1, 0, 0)});
  /** Shows the desktop `to` times as large, where what is at the point `x`, `y` goes to `to_x`, `to_y`. */
  function nearer(to, x, y, to_x = x, to_y = y) {
    // What is typed is kept where it was typed.
    top.querySelector('input')?.blur();
    const now = Math.min(ZOOM_MOST, Math.max(1, to)), base = desk.getBoundingClientRect(), {offsetWidth: width, offsetHeight: height} = desk, inside = (value, most) => Math.min(0, Math.max(value, most));
    const left = base.left - moved.x, up = base.top - moved.y;
    moved = {x: inside(to_x - left - (x - base.left) * now / zoom, width * (1 - now)), y: inside(to_y - up - (y - base.top) * now / zoom, height * (1 - now))};
    zoom = now;
    if (!line) live.removeAttribute('d');
    desk.style.transformOrigin = zoom === 1 ? '' : '0 0'; desk.style.transform = zoom === 1 ? '' : `translate(${moved.x}px, ${moved.y}px) scale(${zoom})`;
    live.setAttribute('stroke-width', thick() * zoom); top.style.setProperty('--high', high() * zoom + 'px');
    whole.hidden = zoom === 1; whole.textContent = Math.round(zoom * 100) + '%';
  }
  const step = by => nearer(zoom * by, innerWidth / 2, innerHeight / 2);
  bar.querySelectorAll('i')[1].before(made('i', {className: 'nears'}), ...[['−', 'Zoom out', 1 / 1.5], ['+', 'Zoom in', 1.5]].map(([textContent, ariaLabel, by]) => made('button', {className: 'nears', textContent, ariaLabel, title: ariaLabel, onclick: () => step(by)})));
  const top = made('div', {id: 'pen', tabIndex: -1, hidden: true}, sheet, wrong, whole, bar);
  document.body.append(top);
  function pick(name) { tool = name; top.dataset.tool = name; for (const button of tools) button.setAttribute('aria-pressed', button.textContent === name); }
  function starts() { document.activeElement?.blur(); pick('Pen'); top.hidden = false; document.body.classList.add('pen'); top.focus(); }
  function ends() { top.querySelector('input')?.blur(); line = null; live.removeAttribute('d'); nearer(1, 0, 0); top.hidden = true; document.body.classList.remove('pen'); }
  const erased = new Set();
  function erase(x, y) {
    for (const [dx, dy] of [[0, 0], [FINGER, 0], [-FINGER, 0], [0, FINGER], [0, -FINGER]]) {
      const node = document.elementsFromPoint(x + dx, y + dy).map(node => node.closest('[data-mark]')).find(node => node && !erased.has(node));
      if (!node) continue;
      erased.add(node);
      // Its number may be another once those before are gone.
      const which = JSON.stringify(marks[node.dataset.mark - 1]);
      change(() => { const drop = marks.findIndex(one => JSON.stringify(one) === which) + 1; return drop ? {drop} : null; });
      return;
    }
  }
  function write(at_x, y) {
    // Before the field opens: a phone's keyboard moves the windows.
    const x = Math.min(at_x, innerWidth - 160), add = placed([[x + 4, y + high() * zoom * .28]], high());
    const field = made('input', {ariaLabel: 'Note', maxLength: 300, autocomplete: 'off'}), seen = window.visualViewport, line_high = high() * zoom;
    const sets = () => { field.style.top = Math.min(y - line_high * .78, seen.offsetTop + seen.height - line_high * 1.4 - 8) + 'px'; };
    field.style.left = x + 'px'; sets(); seen.addEventListener('resize', sets);
    field.onkeydown = event => { event.stopPropagation(); if (event.isComposing) return; if (event.key === 'Escape') field.value = ''; if (event.key === 'Enter' || event.key === 'Escape') field.blur(); };
    field.onblur = () => { seen.removeEventListener('resize', sets); field.remove(); const note = bare(field.value.trim()); if (note) change(() => ({add: {...add, note}})); };
    top.append(field); field.focus();
  }
  // Two fingers make it larger, and move it.
  const fingers = new Map();
  const between = () => { const [a, b] = [...fingers.values()]; return {x: (a.x + b.x) / 2, y: (a.y + b.y) / 2, far: Math.hypot(a.x - b.x, a.y - b.y) || 1}; };
  const lifts = event => fingers.delete(event.pointerId);
  let typed = null;
  // As it ends, since it may be the first of two fingers.
  sheet.addEventListener('click', event => { if (tool === 'Text' && !typed) write(event.clientX, event.clientY); });
  sheet.addEventListener('pointerdown', event => {
    // The palm that rests beside a pen.
    if (event.pointerType === 'touch' && line && hand.pointerType === 'pen') return;
    if (event.pointerType === 'pen') fingers.clear();
    if (event.pointerType === 'touch') { if (event.isPrimary) fingers.clear(); fingers.set(event.pointerId, {x: event.clientX, y: event.clientY}); }
    if (fingers.size > 1) { line = null; live.removeAttribute('d'); top.querySelector('input')?.blur(); }
    if (!event.isPrimary || event.button) return;
    const {clientX: x, clientY: y} = event;
    // A field that is open is done first, by this press.
    if (tool === 'Text') { typed = top.querySelector('input'); typed?.blur(); return; }
    sheet.setPointerCapture(event.pointerId); line = [[x, y]]; hand = event;
    if (tool === 'Erase') erase(x, y);
  });
  sheet.addEventListener('pointermove', event => {
    if (fingers.size > 1 && fingers.has(event.pointerId)) {
      const was = between(); fingers.set(event.pointerId, {x: event.clientX, y: event.clientY}); const now = between();
      return fingers.size === 2 ? nearer(zoom * now.far / was.far, was.x, was.y, now.x, now.y) : undefined;
    }
    if (!line || event.pointerId !== hand.pointerId) return;
    if (tool === 'Erase') return erase(event.clientX, event.clientY);
    const parts = event.getCoalescedEvents?.() ?? [];
    for (const {clientX: x, clientY: y} of parts.length ? parts : [event]) { const [was_x, was_y] = line.at(-1); if (Math.hypot(x - was_x, y - was_y) >= STEP) line.push([x, y]); }
    live.setAttribute('d', 'M' + line.map(at => at.join(' ')).join('L'));
  });
  sheet.addEventListener('pointerup', event => {
    lifts(event);
    if (!line || event.pointerId !== hand.pointerId) return;
    const whole = line; line = null;
    if (tool === 'Pen') { const add = placed(whole); change(() => ({add})).then(() => { if (!line && !wrong.textContent) live.removeAttribute('d'); }); }
  });
  sheet.addEventListener('pointercancel', event => { lifts(event); if (line && event.pointerId !== hand.pointerId) return; line = null; live.removeAttribute('d'); });
  sheet.addEventListener('wheel', event => {
    event.preventDefault();
    if (line) return;
    const {clientX: x, clientY: y, deltaX, deltaY} = event, by = event.deltaMode ? 16 : 1;
    // A trackpad tells of two fingers that go apart as of a wheel with Ctrl.
    if (event.ctrlKey || event.metaKey) nearer(zoom * Math.exp(-Math.max(-50, Math.min(50, deltaY * by)) / 100), x, y); else if (zoom > 1) nearer(zoom, x, y, x - deltaX * by, y - deltaY * by);
  }, {passive: false});
  addEventListener('keydown', event => {
    // A question of the page's has the keys while it stands.
    if (top.hidden || document.body.classList.contains('asking') || (event.target !== document.body && !top.contains(event.target))) return;
    if (event.key === 'Escape') ends();
    else if (event.key.toLowerCase() === 'z' && (event.metaKey || event.ctrlKey)) { event.preventDefault(); bar.querySelectorAll('button')[3].click(); }
    else if ((event.metaKey || event.ctrlKey) && /^[-+=0]$/.test(event.key)) { event.preventDefault(); if (event.key === '0') nearer(1, 0, 0); else step(event.key === '-' ? 1 / 1.5 : 1.5); }
  });
  desk.addEventListener('click', event => { if (event.target.closest('.pencil')) starts(); });
  return {fresh, starts};
}
