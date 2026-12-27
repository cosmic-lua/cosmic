// What can be done with words that are selected, in a talk, a file, a page or a terminal, by buttons beside them: to open what they name, to run
// them, and to remark on them. A remark is a note for an agent: the words, the place where they stand, and what the person writes in the line that
// opens there. Add keeps it with the others that wait for that agent, and Send sends them all. `LINE | comment WORDS` in a terminal does so with what the line prints.
import {made as make} from './dom.js';
import {PHONE} from './phone.js';
import {ran_in} from './taps.js';

const WORDS_MOST = 1500, NAME_MOST = 120, NAMED_MOST = 500, AGAIN_MS = 350;

/** `words` with where they are from, as the message says it. */
export function quoted({words, from, most = WORDS_MOST}) {
  words = words.replace(/\r\n?/g, '\n').replace(/[^\S\n]+$/gm, '').replace(/^\n+|\n+$/g, '');
  if (words.length > most) words = words.slice(0, most * .7) + ' … ' + words.slice(-most * .3);
  return words.split('\n').map(line => `> ${line}`).join('\n') + `\n(${from.slice(0, NAME_MOST)})\n`;
}
/** The notes as one text: each with what the person wrote on it. */
export const noted = notes => notes.map(one => quoted(one) + (one.remark ? `\n${one.remark}\n` : '')).join('\n');

/** The lines from `start` to `end` of `text`, as words. */
function lines(text, start, end) {
  const line = at => text.slice(0, at).split('\n').length, first = line(start), last = line(Math.max(start, end - 1));
  return first === last ? `line ${first}` : `lines ${first} to ${last}`;
}

/** The text that `node` belongs to, as one: a message, a page, a file, a terminal, or what else a window shows. */
export const place_of = node => (node?.nodeType === 1 ? node : node?.parentElement)?.closest('.theirs, .mine, .page, .text, .term, .window > .body');

/** What is selected, and where it is from: `{words, raw, from, w, at, folder, range}`, or null: `words` has no keys in it, and `folder` is where the line ran
 *  that printed it in a terminal. `page` tells of the windows. */
async function selected(page) {
  const field = document.activeElement, chosen = getSelection();
  if (field?.matches?.('.editor textarea') && field.selectionEnd > field.selectionStart) {
    const {selectionStart: start, selectionEnd: end, value} = field, w = page.holds(field);
    if (!w || !value.slice(start, end).trim()) return null;
    return {words: page.bare(value.slice(start, end)), raw: value.slice(start, end), from: `${JSON.stringify(w.key.replace(/^edit /, ''))}, ${lines(value, start, end)}`, w, at: null, field};
  }
  if (!chosen.rangeCount || chosen.isCollapsed) return null;
  return told(page, chosen.getRangeAt(0), chosen.toString());
}
/** The same for `words`, which stand at `range`, by the line at `place`, and where they are `seen` otherwise, with that. */
async function told(page, range, words, place = range, seen = page.bare(words)) {
  const within = place_of(range.startContainer), w = within && page.holds(within);
  // Words of two messages, or of two windows, have no one place.
  if (!w || place_of(range.endContainer) !== within || !words.trim()) return null;
  const all = range.getClientRects(), at = all[all.length - 1] ?? range.getBoundingClientRect(), said = from => ({words: seen, raw: words, from, w, at, range: range.cloneRange(), folder: ran_in(place.startContainer, place.startOffset)});
  if (within.matches('.talk *') && !within.closest('.term')) return said(within.matches('.mine') ? (/^(“[^]*?” says: |From [^]*?:\n\n)/.test(within.textContent) ? 'a page or another agent wrote that, not I' : 'I wrote that') : 'you wrote that');
  // In a chat the person's words are a quote, and a quote of the agent's stands in another.
  if (within.matches('.told .page')) return said(!within.querySelector(':scope > blockquote > :not(blockquote)') ? 'you wrote that' : /^\s*(“[^]*?” says: |From [^]*?:\n)/.test(within.textContent) ? 'a page or another agent wrote that, not I' : 'I wrote that');
  if (within.closest('.term')) return said(`in the terminal of window ${w.id}`);
  // An app has no file of its own to name.
  if (within.matches('.body') || !w.path) return said(`in window ${w.id}, ${JSON.stringify(w.name ?? w.heading())}`);
  const path = JSON.stringify(w.path);
  if (within.matches('.text')) { const before = range.cloneRange(); before.selectNodeContents(within); before.setEnd(range.startContainer, range.startOffset); const start = before.toString().length; return said(`${path}, ${lines(within.textContent, start, start + words.length)}`); }
  // Rendered: its line is known where the file has the words once.
  const {text} = await w.says(), first = words.trim().split('\n')[0].slice(0, 60), found = text.indexOf(first);
  return said(found >= 0 && text.indexOf(first, found + 1) < 0 ? `${path}, ${lines(text, found, found + 1)}` : path);
}

/** The element that holds all of `range`. */
const around = ({commonAncestorContainer: node}) => node.nodeType === 1 ? node : node.parentElement;

/** Puts the buttons beside each selection: Open for what names something, Run for a line of the shell, and Comment. `page` has `holds(node)`, the
 *  window around it; `bare(text)`, with no keys in it; `may(w)`, whether a talk can take a remark on `w`; `opens(got)`, which gives what opens the words,
 *  or null; `runs(got)`; `talks(w)`, the chats that may take a remark on `w`, `{id, title}`, the likeliest first; `adds(id, note)` and `sends(id)`; and `lit()`, as light.js has it.
 *  On a phone they stand at the foot of the window, and a chat has no message field but them: `front()` is the window in front, `chat(w)` its chat, where it is one, and `waits(w)` the chat that has notes
 *  waiting for what is said in `w`: {id, notes, drop(note), draft}, where `draft` is what could not be sent, and `drafts()` takes it. `says(id, text)` sends that, with the notes.
 *  This gives `show(got)`, which shows them for words of a frame, whose selection its page alone knows, `remarks(got)`, which opens the line for a remark, `look()`, after a press on what is lit or where another piece is, and `chosen()`, what is selected or lit now, or null. */
export function commenting(page) {
  const row = document.createElement('div'), button = (textContent, id) => Object.assign(document.createElement('button'), {textContent, id});
  const [opens, runs, comments, all] = [button('Open', 'open'), button('Run', 'run'), button('Comment', 'comment'), button('', 'sendall')];
  row.id = 'selected'; row.hidden = true; row.append(opens, runs, comments, all); document.body.append(row);
  // `old`: something else may be meant by now, and the row is to be drawn anew.
  let pointer = null, turn = 0, late, now = null, framed = null, old = false;
  const hide = () => { for (const one of [row, ...row.children]) one.hidden = true; now = null; turn++; };
  /** On a phone the row stays where it is until it is drawn anew, and does not flicker. */
  const ages = () => { if (PHONE.matches) old = true; else hide(); };
  /** Shows what opens and runs `got`, unless something else came first. */
  const draws = async (got, mine) => {
    // Of what is lit, Open takes the name under the press, and Run only what is one line.
    const lines = /\S\s*\n\s*\S/.test(got.raw), names = got.lit ? {...got, raw: got.name} : got;
    // Nor is a line of prose one, but for the code in it.
    const prose = got.lit && !got.at_code;
    const does = names.raw && names.raw.length <= NAMED_MOST && (got.lit || !lines) ? await page.opens(names).catch(() => null) : null;
    if (mine !== turn) return false;
    now = {...got, does}; opens.hidden = !does; runs.hidden = !!got.framed || !!got.w.agent || !!got.lit && (lines || prose);
    return true;
  };
  // Above what a tap in a terminal offers (taps.js).
  const stands = w => { const words = w.body.querySelector(':scope > #words'); row.style.setProperty('--foot', (words?.checkVisibility() ? words.getBoundingClientRect().top : w.body.getBoundingClientRect().bottom) + 'px'); };
  /** The row on a phone, for `got` or, in a chat, for nothing: Write has the place of a message field there. */
  const foot = async (got, mine) => {
    const w = page.front();
    if (!w || (got && got.w !== w)) got = null;
    if (got && !await draws(got, mine)) return;
    if (!got) { now = null; opens.hidden = runs.hidden = true; }
    old = false;
    const chat = page.chat(w), {notes = [], draft = false} = page.waits(w) ?? {};
    comments.hidden = !(chat || (got && page.may(w))); comments.textContent = draft && chat ? 'Edit message' : got ? 'Comment' : 'Write';
    all.hidden = comments.hidden || !notes.length; all.textContent = notes.length === 1 ? 'Send 1 note' : `Send all ${notes.length}`;
    row.hidden = remarks.open() || (opens.hidden && runs.hidden && comments.hidden);
    if (!row.hidden) stands(w);
  };
  const show = async got => {
    const mine = ++turn;
    if (PHONE.matches && !document.body.classList.contains('typing')) return foot(got, mine);
    old = false;
    if (!got) return hide();
    comments.textContent = 'Comment'; all.hidden = true;
    if (!await draws(got, mine)) return;
    comments.hidden = !page.may(got.w); row.hidden = opens.hidden && runs.hidden && comments.hidden;
    if (row.hidden) return;
    stands(got.w);
    const box = got.field?.getBoundingClientRect(), {offsetWidth: width, offsetHeight: height} = row;
    // A field does not tell where its selection is: the buttons go to where the pointer was last, if that is in it.
    const [x, y] = !box ? [got.at.right, got.at.bottom] : pointer && pointer.x > box.left && pointer.x < box.right && pointer.y > box.top && pointer.y < box.bottom ? [pointer.x, pointer.y + 8] : [box.right, box.bottom - height - 8];
    if (got.lit) {
      // Beside what is lit, or above it, so that the next press finds the text below.
      const {top, right} = got.range.getBoundingClientRect(), beside = right + width + 16 < innerWidth;
      row.style.left = (beside ? right + 14 : innerWidth - width - 8) + 'px'; row.style.top = Math.max(8, beside ? top - 4 : top - height - 8) + 'px'; return;
    }
    row.style.left = Math.max(8, Math.min(innerWidth - width - 8, x - width / 2)) + 'px';
    row.style.top = Math.max(8, Math.min(innerHeight - height - 8, y + 6)) + 'px';
  };
  /** What is lit, with the whole line where that alone shows that a key is in it, and the name at the place of the press; `pressed` says that only what was lit by a press is meant. */
  const lit = async pressed => { const one = page.lit(); if (!one || (pressed && !one.pressed)) return null; const {words, lines} = one, whole = page.bare(lines), seen = whole === lines || whole.includes(words) ? page.bare(words) : whole, got = await told(page, one.range, words, one.place, seen); return got && {...got, lit: true, name: one.name, at_code: !place_of(one.range.startContainer)?.matches('.page') || !!around(one.range).closest('pre, code')}; };
  // On a phone they stand at the foot of the window for whatever is lit, but while the person types.
  const look = async () => { const mine = ++turn, got = await (async () => await selected(page) ?? await lit(!PHONE.matches || document.body.classList.contains('typing')))().catch(() => null); if (mine === turn) await show(got); };
  const soon = () => { clearTimeout(late); late = setTimeout(look, 200); };
  document.addEventListener('selectionchange', () => { ages(); soon(); });
  // What another window has is not for this one.
  let last = null;
  document.addEventListener('turn', () => { if (!PHONE.matches) return; const w = page.front(); if (w === last) ages(); else hide(); last = w; soon(); });
  addEventListener('pointerup', event => { pointer = {x: event.clientX, y: event.clientY}; if (!row.contains(event.target)) soon(); }, true);
  // On a phone the page scrolls as the keyboard goes, and the row stands at the bottom, beside no text.
  addEventListener('scroll', () => { if (PHONE.matches) soon(); else hide(); }, true);
  // The foot of the window is elsewhere once a keyboard has come or gone, and while the person types only a selection has buttons.
  for (const what of [self, self.visualViewport]) what?.addEventListener('resize', () => { if (!PHONE.matches) return; requestAnimationFrame(() => { const w = page.front(); if (w && !row.hidden) stands(w); }); soon(); });
  PHONE.addEventListener('change', () => { hide(); soon(); });
  // The selection stays while one is pressed.
  row.onpointerdown = row.onmousedown = event => event.preventDefault();
  const does = go => async () => { if (old) await look(); const it = now; hide(); if (it) go(it); };
  opens.onclick = does(it => it.does());
  runs.onclick = does(it => page.runs(it));
  const remarks = remarking(page, () => { ages(); soon(); });
  const beside = does(it => { const {left, top} = row.style; getSelection().removeAllRanges(); remarks(it, {left, top}); });
  // The keyboard opens only in the press itself, so what is meant comes after it.
  comments.onclick = () => { if (!PHONE.matches) return beside(); const w = page.front(), got = page.chat(w) && page.waits(w)?.draft ? Promise.resolve(null) : chosen(); row.hidden = true; remarks.begins(w, got); getSelection().removeAllRanges(); };
  // With what the chat could not take before.
  all.onclick = () => { const w = page.front(), {id, draft} = page.waits(w) ?? {}; if (id === undefined) return; if (draft) page.says(id, page.drafts(id)); else page.sends(id); };
  return {
    remarks, look: () => { ages(); soon(); }, show: got => { framed = got; return show(got); }, chosen,
  };
  // What is selected in a frame is known from what the frame said last. With nothing selected it is what is lit.
  async function chosen() { return await selected(page) ?? (framed?.w.node.matches('.front') && framed.frame.isConnected ? framed : null) ?? await lit(false); }
}

/** The line in which the person writes a remark on `got`: Enter adds it to the notes that wait, and Send, or Ctrl and Enter, sends them all. On a phone it is the one place to write to an agent, at the
 *  foot of the screen: `begins(w, got)` opens it for what is said in `w`, with the promise of what it is about, or of null, and Enter is a new line. `open()` says whether it is there, and `over()` hears that it went. */
function remarking(page, over) {
  const form = make('form', {id: 'remark', hidden: true}), waiting = make('div', {className: 'waits', hidden: true}), words = make('p'), field = make('textarea', {rows: 2, ariaLabel: 'Your remark'}), to = make('select', {ariaLabel: 'Agent that gets it'});
  const add = make('button', {textContent: 'Add'}), send = make('button', {type: 'button', textContent: 'Send'}), row = make('div', {className: 'do'});
  const wrong = make('p', {className: 'bad', role: 'status'}), off = make('button', {type: 'button', textContent: '×', ariaLabel: 'Drop this remark'}), none = make('button', {type: 'button', textContent: '×', ariaLabel: 'Leave these words out'}), said = make('span');
  words.append(said, none); row.append(to, off, add, send); form.append(waiting, words, field, wrong, row); document.body.append(form);
  // `now` is what the remark is on, with `words` where it is on some, and `ready` comes once that is known.
  let now = null, ready = null, phone = false;
  // The second tap of two on a button here is for nothing that stands behind it.
  let went = -Infinity;
  for (const what of ['touchend', 'pointerdown', 'mousedown', 'mouseup', 'click']) addEventListener(what, event => { if (event.isTrusted && performance.now() - went < AGAIN_MS) { event.stopImmediatePropagation(); event.preventDefault(); } }, {capture: true, passive: false});
  const shut = () => { if (phone && !form.hidden) went = performance.now(); form.hidden = true; now = ready = null; field.value = wrong.textContent = ''; over(); };
  /** Lists the chats, with the likeliest one chosen, or, `still`, the one that is. */
  const lists = still => { const was = still ? to.value : null; to.replaceChildren(...page.talks(now.w).map(({id, title}) => make('option', {value: id, textContent: title}))); if ([...to.options].some(({value}) => value === was)) to.value = was; };
  /** Draws what waits for the chosen chat, what this is on, and what the buttons do. */
  const draw = () => {
    if (!now) return;
    const {notes = [], drop} = (phone && page.waits(now.w, to.value)) || {}, count = notes.length + 1;
    waiting.hidden = !notes.length;
    waiting.replaceChildren(...notes.map(one => make('p', {}, make('span', {}, one.words.replace(/\s+/g, ' ').trim().slice(0, 200), make('b', {textContent: one.remark ?? ''})), make('button', {type: 'button', textContent: '×', ariaLabel: 'Drop this note', onclick: () => { drop(one); draw(); }}))));
    words.hidden = !now.words; none.hidden = !phone; said.textContent = now.words?.replace(/\s+/g, ' ').trim().slice(0, 200) ?? '';
    field.placeholder = now.words ? 'Your remark' : 'Message';
    add.hidden = !now.words; add.className = phone ? '' : 'main'; send.className = phone ? 'main' : '';
    send.textContent = notes.length ? `Send all ${field.value.trim() || now.words ? count : notes.length}` : 'Send';
    send.disabled = phone && !notes.length && !field.value.trim() && !now.words;
    if (phone) { field.style.height = 'auto'; field.style.height = field.scrollHeight + 2 + 'px'; } else field.style.height = '';
  };
  /** Keeps the note, and gives the chat that has it. Where that chat takes none, the line stays, and says why. */
  const adds = () => {
    const {range, words, from} = now;
    try { const id = page.adds(to.value, {words, from, range, remark: field.value.trim()}); shut(); return id; } catch (error) { lists(true); draw(); wrong.textContent = error.message; return null; }
  };
  const sends = () => {
    if (now.words) { const id = adds(); if (id !== null) page.sends(id); return; }
    const text = field.value;
    try { page.says(to.value, text); shut(); } catch (error) { lists(true); draw(); wrong.textContent = error.message; }
  };
  /** Does `go` once it is known what this is on, unless it is another by then. */
  const then = go => async () => { const mine = ready; await mine; if (now && mine === ready) go(); };
  const [keeps, gives] = [then(() => adds()), then(() => sends())];
  off.onclick = shut; to.onchange = draw; field.addEventListener('input', () => { wrong.textContent = ''; draw(); });
  none.onclick = () => { ready = null; now = {w: now.w}; draw(); field.focus(); };
  form.onsubmit = event => { event.preventDefault(); if (event.isTrusted && now?.words) keeps(); };
  send.onclick = event => { if (event.isTrusted && now) gives(); };
  // The keyboard stays while a button is pressed.
  row.onpointerdown = row.onmousedown = event => { if (phone && event.target.closest('button')) event.preventDefault(); };
  field.onkeydown = event => {
    if (event.key === 'Escape') { event.preventDefault(); return shut(); }
    if (event.key !== 'Enter' || event.shiftKey || event.isComposing || !event.isTrusted || (phone && !event.ctrlKey && !event.metaKey)) return;
    event.preventDefault(); if (event.ctrlKey || event.metaKey || !now?.words) gives(); else keeps();
  };
  const begins = (w, got) => {
    phone = true; wrong.textContent = ''; now = {w}; lists();
    const mine = ready = got.catch(() => null).then(got => { if (mine === ready && got) { now = got; lists(true); draw(); } });
    form.hidden = false; field.focus();
    // What the chat could not take comes back to be sent.
    const draft = page.chat(w) && page.waits(w)?.draft ? page.drafts(page.waits(w).id) : ''; if (draft) field.value = field.value.trim() ? `${field.value} ${draft}` : draft;
    draw();
  };
  const places = (at = {}) => {
    const {offsetWidth: width, offsetHeight: height} = form, room = self.visualViewport?.height ?? innerHeight, put = (wish, most) => Math.max(8, Math.min(most - 8, Number.isFinite(wish) ? wish : most / 2)) + 'px';
    form.style.left = put(parseFloat(at.left), innerWidth - width); form.style.top = put(parseFloat(at.top), room - height);
  };
  // A window of the browser that grew or shrank, or a tablet that was turned: what is written stays. Only on a phone is a remark on nothing.
  PHONE.addEventListener('change', () => { if (form.hidden) return; phone = PHONE.matches; draw(); if (!phone) places(); });
  const opens = (got, at = {}) => {
    // What was written on other words is not lost.
    if (now?.words && field.value.trim() && adds() === null) return;
    if (PHONE.matches) return begins(got.w ?? page.front(), Promise.resolve(got));
    phone = false; ready = null; now = got; wrong.textContent = ''; lists(); form.hidden = false; draw();
    places(at); field.focus();
  };
  return Object.assign(opens, {begins, open: () => !form.hidden});
}
