// The window of an app that is Teal alone, the file apps/NAME.tl (cosmic/ui.tl). The program runs with an agent's rights, as what
// a page of an agent's runs does. It says what the window shows as data, a line of JSON for each view, and hears what the person
// does there. Each part is one of PARTS, which this page makes: no markup, style, address or script of the app's comes here, so
// its window needs no wall as a drawn page does.
import {named, plainly} from './agent.js';

const LINE_MOST = 4 << 20, ERROR_MOST = 4000, END_MS = 2000, FIRST_MS = 20_000;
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

/** Has `at` hold `parts`: an element stays where its part does, which its key or its place tells. */
function fill(at, parts, tell, heard) {
  const had = new Map([...at.children].map(node => [node.known, node])), seen = new Set(), all = [];
  for (const [i, part] of (Array.isArray(parts) ? parts : []).entries()) {
    const kind = Object.hasOwn(PARTS, part?.kind) ? part.kind : null;
    if (!kind) throw new Error('the app shows a part that this desktop does not know');
    let known = `${kind} ${part.key === undefined ? i : 'key ' + part.key}`;
    while (seen.has(known)) known += ' again';
    seen.add(known);
    const {make, set, kids} = PARTS[kind];
    let node = had.get(known);
    if (!node) { node = make((event, value) => tell(node.does, event, value)); node.known = known; node.classList.add('ui', 'ui-' + kind); }
    node.does = part.id;
    if (part.tone) node.dataset.tone = words(part.tone); else delete node.dataset.tone;
    set(node, part, heard);
    if (kids) fill(kids(node), part.kids, tell, heard);
    all.push(node);
  }
  for (const node of [...at.children]) if (!all.includes(node)) node.remove();
  // One that is where it was is not moved, so that it keeps the caret.
  all.forEach((node, i) => { if (at.children[i] !== node) at.insertBefore(node, at.children[i] ?? null); });
}

/** Has the window `w` be the app that is the file `w.file`. `may()` resolves to whether it may run, and `hand()` gives what acts for it. */
export function runs(w, kernel, {may, hand, note}) {
  let program = null, helper = null, turn = 0, first, timer = null, title = w.name;
  const say = (text, ...more) => w.body.replaceChildren(Object.assign(el('p', text), {className: 'empty'}), ...more);
  /** Ends it once it has done what it heard, so that what it was to keep is kept. */
  const rest = async () => {
    turn++; clearInterval(timer);
    const [one, its] = [program, helper]; program = helper = null;
    if (!one) return;
    one.end();
    const late = setTimeout(() => one.kill(), END_MS);
    await one.done; clearTimeout(late); its.end(); await kernel.saving;
  };
  const start = async () => {
    const before = rest(), mine = turn; let done;
    first = new Promise(ok => { done = ok; }); w.problems = [];
    const over = (text, ...more) => { if (mine !== turn) return; clearInterval(timer); w.problems = [text]; say(text, ...more, Object.assign(el('button', 'Start again'), {className: 'main', onclick: start})); done(); };
    await before;
    if (mine !== turn) return done();
    say('Starting…');
    let yes; try { yes = await may(); } catch (error) { return over(error.message); }
    if (mine !== turn) return done();
    if (!yes) return over('You did not let this app run.');
    const top = Object.assign(el('div'), {className: 'app'}), text = new TextDecoder(), wrong = new TextDecoder();
    let left = '', errors = '', count = 0, view = 0;
    const its = helper = hand(), send = what => one.input(encoder.encode(JSON.stringify(what) + '\n'));
    const tell = (node, event, value) => { if (mine === turn && node !== undefined) send({view, node, event, value, count: ++count}); };
    const shows = line => {
      const now = JSON.parse(line);
      view = now.view;
      title = w.name = plainly(words(now.title)).slice(0, 100) || title; w.title(title);
      fill(top, [now.root], tell, now.count === count);
      if (!top.isConnected) w.body.replaceChildren(top);
      if (now.every && timer === null) timer = setInterval(() => { if (!document.hidden) send({tick: true}); }, now.every * 1000);
      done();
    };
    timer = null;
    const one = program = kernel.start([w.file], {agent: its, inside: true, env: {HOME: '/home/tab', COSMIC_WINDOW: '1'}, out: (bytes, fd) => {
      if (fd === 2) { errors = (errors + wrong.decode(bytes, {stream: true})).slice(-ERROR_MOST); return; }
      if (mine !== turn) return;
      left += text.decode(bytes, {stream: true});
      const lines = left.split('\n'); left = lines.pop();
      try {
        if (left.length > LINE_MOST) throw new Error('a view of the app has more than 4 MB');
        // What it prints for itself is no view.
        for (const line of lines) if (line.startsWith('{') && /"root":/.test(line)) shows(line); else if (line) note(`${title}: ${line.slice(0, 500)}`);
      } catch (error) { errors = error.message; one.kill(1); }
    }});
    w.heard = send;
    send({});
    const status = await one.done;
    its.end(); if (program === one) { program = helper = null; w.heard = null; }
    over(status ? 'The app has ended, as something went wrong.' : 'The app has ended.', el('pre', errors.trim()));
  };
  w.kind = () => 'app'; w.says = async () => ({text: [w.body.innerText, ...w.problems].join('\n')});
  // Many files that change at once are told at once.
  let late = null;
  const files = new Set();
  w.hears = ({what, path}) => {
    if (what !== 'file' || !program || path === w.file) return;
    files.add(path); late ??= setTimeout(() => { late = null; w.heard?.({files: [...files]}); files.clear(); }, 50);
  };
  /** Resolves once it shows something, or has ended. */
  w.check = async () => { await Promise.race([first, new Promise(done => setTimeout(done, FIRST_MS))]); return w.problems; };
  Object.assign(w, {rest, draws: start, gone: rest});
  start();
}
/** What the person is asked for an app whose file an agent, or a program that ran an agent's, wrote unseen. */
export const question = w => [`Let the app ${named(w)} run?`, `A program of an agent's wrote ${w.file}, or changed it. It reads and changes your files. It asks again before it reaches a host.`];
