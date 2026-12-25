// The window of an app that is Teal alone, the file apps/NAME.tl (cosmic/ui.tl). The program runs with an agent's rights, as what
// a page of an agent's runs does. It says what the window shows as data, a line of JSON for each view, and hears what the person
// does there. Each part is one of PARTS, which this page makes: no markup, style, address or script of the app's comes here, so
// its window needs no wall as a drawn page does.
import {named, plainly} from './agent.js';

const LINE_MOST = 4 << 20, ERROR_MOST = 4000, END_MS = 2000, FIRST_MS = 20_000, FRAME_MS = 16, PARTS_MOST = 20_000;
const encoder = new TextEncoder();
const el = (name, ...kids) => { const node = document.createElement(name); node.append(...kids); return node; };
const words = value => typeof value === 'string' ? value : '';
/** Gives `node` what the app says that it holds, once the app has heard all that was done here: until then what is typed goes first. */
const holds = (node, name, value, heard) => { if (heard && node[name] !== value) node[name] = value; };

/** Each part: `make(does)` gives its element, where `does(event, value)` tells the app, and `set` has it show `part`. The parts
 *  within it lie in `kids(node)`, or in it. */
const field = tag => ({
  make: does => {
    const text = el(tag), node = el('label', el('span'), text);
    text.oninput = () => does('change', text.value);
    if (tag === 'input') text.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); does('enter', text.value); } };
    return node;
  },
  set: (node, {text, hint, value}, heard) => { const [label, field] = node.children; label.textContent = words(text); field.placeholder = words(hint); field.ariaLabel = words(text) || words(hint); holds(field, 'value', words(value), heard); },
});
const box = tag => ({make: () => el(tag), set() {}, kids: node => node});
const PARTS = {
  text: {make: () => el('p'), set: (node, {text}) => { node.textContent = words(text); }},
  button: {make: does => { const node = el('button'); node.onclick = () => does('press', ''); return node; }, set: (node, {text, on, off}) => { node.textContent = words(text); node.classList.toggle('main', on === true); node.disabled = off === true; }},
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
  picture: {make: () => el('img'), set: (node, {text, value}) => { const src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(words(value)); node.alt = words(text); if (node.src !== src) node.src = src; }},
  head: {make: () => el('th'), set: (node, {text}) => { node.textContent = words(text); }},
  row: box('div'), column: box('div'), card: box('section'), table: box('table'), line: box('tr'), cell: box('td'),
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
    if (!node) { node = make((event, value) => tell(node.does, event, value)); node.known = known; node.classList.add('ui', 'ui-' + kind); }
    node.does = part.id;
    if (part.tone) node.dataset.tone = words(part.tone); else delete node.dataset.tone;
    set(node, part, heard);
    if (kids) fill(kids(node), part.kids, tell, heard, room);
    all.add(node);
  }
  for (const node of [...at.children]) if (!all.has(node)) node.remove();
  let next = at.firstElementChild;
  // One that is where it was is not moved, and one that is keeps its caret where the browser can do that.
  for (const node of all) if (node === next) next = next.nextElementSibling; else if (node.parentNode === at && at.moveBefore) at.moveBefore(node, next); else at.insertBefore(node, next);
}

/** Has the window `w` be the app that is the file `w.file`, whose text is `w.html`. `may(signal)` resolves to whether it may run, and `hand()` gives
 *  what acts for it. `w.rest` tells the page that a program of the window's may be ended and started again. */
export function runs_app(w, kernel, {may, hand, note}) {
  let program = null, turn = 0, first, timer = null, late = null, title = w.name, asks = new AbortController();
  const say = (text, ...more) => w.body.replaceChildren(Object.assign(el('p', text), {className: 'empty'}), ...more);
  /** Ends it once it has done what it heard, so that what it was to keep is kept; resolves once no program of this file runs, also one of
   *  a window that was closed. */
  const rest = async () => {
    turn++; clearInterval(timer); asks.abort(); asks = new AbortController();
    const one = program; program = null;
    if (one) { one.end(); setTimeout(() => one.kill(), END_MS); }
    await Promise.all([...kernel.live].filter(({agent, words}) => agent?.page?.rest && words[0] === w.file).map(({done}) => done));
    await kernel.saving;
  };
  const start = async () => {
    const before = rest(), mine = turn, {signal} = asks; let done;
    first = new Promise(ok => { done = ok; }); w.problems = [];
    const over = (text, more = '') => { if (mine !== turn) return done(); clearInterval(timer); w.problems = [text, ...(more ? [more] : [])]; say(text, el('pre', more), Object.assign(el('button', 'Start again'), {className: 'main', onclick: start})); done(); };
    await before;
    if (mine !== turn) return done();
    say('Starting…');
    let yes; try { yes = await may(signal); } catch (error) { return over(error.message); }
    if (mine !== turn) return done();
    if (!yes) return over('You did not let this app run.');
    // A yes is for the text that was there.
    const bytes = await kernel.bytes(w.file), now = bytes && new TextDecoder().decode(bytes);
    if (mine !== turn) return done();
    if (now === null) { w.html = null; return over('The file of this app is gone.'); }
    if (now !== w.html) { w.html = now; done(); return start(); }
    const top = Object.assign(el('div'), {className: 'app'}), text = new TextDecoder(), wrong = new TextDecoder(), its = hand();
    // `owed`: the lines that it has not answered, each of which it does with a view.
    let left = '', errors = '', said = '', count = 0, view = 0, owed = 0, newest = null, drawing = null, last = 0;
    const send = what => { owed++; one.input(encoder.encode(JSON.stringify({view, ...what}) + '\n')); };
    const tell = (node, event, value) => { if (mine === turn && node !== undefined) send({node, event, value, count: ++count}); };
    const show = () => {
      drawing = null; last = performance.now();
      const now = JSON.parse(newest); newest = null;
      fill(top, [now.root], tell, now.count === count, {left: PARTS_MOST});
      view = now.view;
      title = w.name = plainly(words(now.title)).slice(0, 100) || title; w.title(title);
      if (!top.isConnected) w.body.replaceChildren(top);
      // Nobody sees it in a tab that is hidden, and one that is still at work is told no more.
      if (now.every && timer === null) timer = setInterval(() => { if (!document.hidden && !owed) send({tick: true}); }, Math.min(Math.max(1, Number(now.every) || 60) * 1000, 2 ** 31 - 1));
      done();
    };
    const shows = () => { drawing = null; if (mine !== turn) return; try { show(); } catch (error) { errors = error.message; one.kill(1); } };
    timer = null;
    const one = program = kernel.start([w.file], {agent: its, inside: true, env: {HOME: '/home/tab', COSMIC_WINDOW: '1'}, out: (bytes, fd) => {
      if (fd === 2) {
        const more = wrong.decode(bytes, {stream: true}), lines = (said + more).split('\n');
        errors = (errors + more).slice(-ERROR_MOST); said = lines.pop().slice(-ERROR_MOST);
        // A write that was refused is told here too, where the app itself knows nothing of it.
        for (const line of lines) { note(`${title}: ${line.slice(0, 500)}`); if (mine === turn && w.problems.length < 20 && !line.startsWith('what the person had stays')) w.problems.push(line.slice(0, 500)); }
        return;
      }
      if (mine !== turn) return;
      const lines = (left + text.decode(bytes, {stream: true})).split('\n'); left = lines.pop();
      if (left.length > LINE_MOST) { errors = 'a view of the app has more than 4 MB'; return one.kill(1); }
      // What it prints for itself is no view.
      for (const line of lines) if (line.startsWith('{') && line.includes('"root":')) { newest = line; owed--; } else if (line) note(`${title}: ${line.slice(0, 500)}`);
      if (newest && drawing === null) { const soon = FRAME_MS - (performance.now() - last); if (soon <= 0) shows(); else drawing = setTimeout(shows, soon); }
    }});
    w.send = send;
    send({});
    const status = await one.done;
    its.end(); clearTimeout(drawing);
    if (program === one) { program = null; w.send = null; }
    over(status ? 'The app has ended, as something went wrong.' : 'The app has ended.', errors.trim());
  };
  w.kind = () => 'app'; // One that is folded away on a phone has no text as it is seen.
  w.says = async () => ({text: w.body.innerText || w.body.textContent});
  const files = new Set();
  /** Tells it that `from` changed the file `path`. Many that change at once are told at once. */
  w.follows = (path, from) => {
    if (!program || from === program || path === w.file) return;
    files.add(path); late ??= setTimeout(() => { late = null; if (program) w.send({files: [...files]}); files.clear(); }, 50);
  };
  /** Resolves once it shows something, or has ended. */
  w.check = async () => { await Promise.race([first, new Promise(done => setTimeout(done, FIRST_MS))]); return w.problems; };
  Object.assign(w, {rest, draws: start, gone: rest});
  start();
}
/** What the person is asked for an app whose file an agent, or a program that ran an agent's, wrote unseen. */
export const question = w => [`Let the app ${named(w)} run?`, `A program of an agent's wrote ${w.file}, or changed it. It reads and changes your files. It asks again before it reaches a host.`];
