// What can be done with words that are selected, in a talk, a file, a page or a terminal, by buttons beside them: to open what they name, to run
// them, and to remark on them. A remark is a note for an agent: the words, the place where they stand, and what the person writes in the line that
// opens there. Add keeps it with the others that wait for that agent, and Send sends them all. `LINE | comment WORDS` in a terminal does so with what the line prints.
import {made as make} from './dom.js';
import {PHONE} from './phone.js';
import {ran_in} from './taps.js';

const WORDS_MOST = 1500, NAME_MOST = 120, NAMED_MOST = 500;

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
 *  This gives `show(got)`, which shows them for words of a frame, whose selection its page alone knows, `remarks(got)`, which opens the line for a remark, `look()`, after a press on what is lit or where another piece is, and `chosen()`, what is selected or lit now, or null. */
export function commenting(page) {
  const row = document.createElement('div'), button = (textContent, id) => Object.assign(document.createElement('button'), {textContent, id});
  const [opens, runs, comments] = [button('Open', 'open'), button('Run', 'run'), button('Comment', 'comment')];
  row.id = 'selected'; row.hidden = true; row.append(opens, runs, comments); document.body.append(row);
  let pointer = null, turn = 0, late, now = null, framed = null;
  const hide = () => { for (const one of [row, ...row.children]) one.hidden = true; now = null; turn++; };
  const show = async got => {
    const mine = ++turn;
    if (!got) return hide();
    // Of what is lit, Open takes the name under the press, and Run only what is one line.
    const lines = /\S\s*\n\s*\S/.test(got.raw), names = got.lit ? {...got, raw: got.name} : got;
    // Nor is a line of prose one, but for the code in it.
    const prose = got.lit && !got.at_code;
    const does = names.raw && names.raw.length <= NAMED_MOST && (got.lit || !lines) ? await page.opens(names).catch(() => null) : null;
    if (mine !== turn) return;
    now = {...got, does}; opens.hidden = !does; runs.hidden = !!got.framed || !!got.w.agent || !!got.lit && (lines || prose); comments.hidden = !page.may(got.w);
    row.hidden = opens.hidden && runs.hidden && comments.hidden;
    if (row.hidden) return;
    // Above the message field of a chat, so that the person can write there.
    row.style.setProperty('--foot', (got.w.body.querySelector(':scope > .say')?.getBoundingClientRect().top ?? got.w.body.getBoundingClientRect().bottom) + 'px');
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
  document.addEventListener('selectionchange', () => { hide(); soon(); });
  addEventListener('pointerup', event => { pointer = {x: event.clientX, y: event.clientY}; if (!row.contains(event.target)) soon(); }, true);
  // On a phone the page scrolls as the keyboard goes, and the row stands at the bottom, beside no text.
  addEventListener('scroll', () => { if (PHONE.matches) soon(); else hide(); }, true);
  // The foot of the window is elsewhere once a keyboard has come or gone, and while the person types only a selection has buttons.
  for (const what of [self, self.visualViewport]) what?.addEventListener('resize', () => { if (PHONE.matches) soon(); });
  // The selection stays while one is pressed.
  row.onpointerdown = row.onmousedown = event => event.preventDefault();
  const does = go => () => { const it = now; hide(); if (it) go(it); };
  opens.onclick = does(it => it.does());
  runs.onclick = does(it => page.runs(it));
  const remarks = remarking(page);
  comments.onclick = does(it => { const {left, top} = row.style; getSelection().removeAllRanges(); remarks(it, {left, top}); });
  return {
    remarks, look: () => { hide(); soon(); }, show: got => { framed = got; return show(got); },
    // What is selected in a frame is known from what the frame said last. With nothing selected it is what is lit.
    chosen: async () => await selected(page) ?? (framed?.w.node.matches('.front') && framed.frame.isConnected ? framed : null) ?? await lit(false),
  };
}

/** The line in which the person writes a remark on `got`: Enter adds it to the notes that wait, and Send, or Ctrl and Enter, sends them all. */
function remarking(page) {
  const form = make('form', {id: 'remark', hidden: true}), words = make('p'), field = make('textarea', {rows: 2, placeholder: 'Your remark', ariaLabel: 'Your remark'}), to = make('select', {ariaLabel: 'Agent that gets it'});
  const add = make('button', {className: 'main', textContent: 'Add'}), send = make('button', {type: 'button', textContent: 'Send'}), row = make('div');
  const wrong = make('p', {className: 'bad', role: 'status'}), off = make('button', {type: 'button', textContent: '×', ariaLabel: 'Drop this remark'});
  row.append(to, off, add, send); form.append(words, field, wrong, row); document.body.append(form);
  let now = null;
  const shut = () => { form.hidden = true; now = null; field.value = wrong.textContent = ''; };
  const lists = () => to.replaceChildren(...page.talks(now.w).map(({id, title}) => make('option', {value: id, textContent: title})));
  /** Keeps the note, and gives the chat that has it. Where that chat takes none, the line stays, and says why. */
  const adds = () => {
    const {range, words, from} = now;
    try { const id = page.adds(to.value, {words, from, range, remark: field.value.trim()}); shut(); return id; } catch (error) { lists(); wrong.textContent = error.message; return null; }
  };
  const sends = () => { const id = adds(); if (id !== null) page.sends(id); };
  off.onclick = shut;
  form.onsubmit = event => { event.preventDefault(); if (event.isTrusted && now) adds(); };
  send.onclick = event => { if (event.isTrusted && now) sends(); };
  field.onkeydown = event => {
    if (event.key === 'Escape') { event.preventDefault(); return shut(); }
    if (event.key !== 'Enter' || event.shiftKey || event.isComposing || !event.isTrusted) return;
    event.preventDefault(); if (event.ctrlKey || event.metaKey) sends(); else adds();
  };
  return (got, at = {}) => {
    // What was written on other words is not lost.
    if (now && field.value.trim() && adds() === null) return;
    now = got; wrong.textContent = ''; words.textContent = got.words.replace(/\s+/g, ' ').trim().slice(0, 200);
    lists();
    form.hidden = false;
    const {offsetWidth: width, offsetHeight: height} = form, room = self.visualViewport?.height ?? innerHeight, put = (wish, most) => Math.max(8, Math.min(most - 8, Number.isFinite(wish) ? wish : most / 2)) + 'px';
    form.style.left = put(parseFloat(at.left), innerWidth - width); form.style.top = put(parseFloat(at.top), room - height);
    field.focus();
  };
}
