// What can be done with words that are selected, in a talk, a file, a page or a terminal, by buttons beside them: to open what they name, to run
// them, and to remark on them, which puts the words above the message that the person writes, with the place where they stand. `LINE | comment WORDS` in a terminal does so with what the line prints.
import {PHONE} from './phone.js';
import {ran_in} from './taps.js';

const WORDS_MOST = 1500, NAME_MOST = 120, NAMED_MOST = 500;

/** `words` with where they are from, as the message says it. */
export function quoted({words, from, most = WORDS_MOST}) {
  words = words.replace(/\r\n?/g, '\n').replace(/[^\S\n]+$/gm, '').replace(/^\n+|\n+$/g, '');
  if (words.length > most) words = words.slice(0, most * .7) + ' … ' + words.slice(-most * .3);
  return words.split('\n').map(line => `> ${line}`).join('\n') + `\n(${from.slice(0, NAME_MOST)})\n`;
}

/** The lines from `start` to `end` of `text`, as words. */
function lines(text, start, end) {
  const line = at => text.slice(0, at).split('\n').length, first = line(start), last = line(Math.max(start, end - 1));
  return first === last ? `line ${first}` : `lines ${first} to ${last}`;
}

/** What is selected, and where it is from: `{words, raw, from, w, at, folder}`, or null: `words` has no keys in it, and `folder` is where the line ran
 *  that printed it in a terminal. `page` tells of the windows. */
async function selected(page) {
  const field = document.activeElement, chosen = getSelection();
  if (field?.matches?.('.editor textarea') && field.selectionEnd > field.selectionStart) {
    const {selectionStart: start, selectionEnd: end, value} = field, w = page.holds(field);
    if (!w || !value.slice(start, end).trim()) return null;
    return {words: page.bare(value.slice(start, end)), raw: value.slice(start, end), from: `${JSON.stringify(w.key.replace(/^edit /, ''))}, ${lines(value, start, end)}`, w, at: null, field};
  }
  if (!chosen.rangeCount || chosen.isCollapsed) return null;
  const range = chosen.getRangeAt(0), of = node => (node.nodeType === 1 ? node : node.parentElement)?.closest('.theirs, .mine, .page, .text, .term, .window > .body');
  const within = of(range.startContainer), w = within && page.holds(within), words = chosen.toString();
  // Words of two messages, or of two windows, have no one place.
  if (!w || of(range.endContainer) !== within || !words.trim()) return null;
  const all = range.getClientRects(), at = all[all.length - 1] ?? range.getBoundingClientRect(), said = from => ({words: page.bare(words), raw: words, from, w, at, folder: ran_in(range.startContainer, range.startOffset)});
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

/** Puts the buttons beside each selection: Open for what names something, Run for a line of the shell, and Comment. `page` has `holds(node)`, the
 *  window around it; `bare(text)`, with no keys in it; `may(w)`, whether a talk can take a remark on `w`; `opens(got)`, which gives what opens the words,
 *  or null; and `runs(got)` and `comments(got)`. This gives what shows them for words of a frame, whose selection its page alone knows. */
export function commenting(page) {
  const row = document.createElement('div'), button = (textContent, id) => Object.assign(document.createElement('button'), {textContent, id});
  const [opens, runs, comments] = [button('Open', 'open'), button('Run', 'run'), button('Comment', 'comment')];
  row.id = 'selected'; row.hidden = true; row.append(opens, runs, comments); document.body.append(row);
  let pointer = null, turn = 0, late, now = null;
  const hide = () => { for (const one of [row, ...row.children]) one.hidden = true; now = null; turn++; };
  const show = async got => {
    const mine = ++turn;
    if (!got) return hide();
    const does = got.raw.length <= NAMED_MOST && !/\S\s*\n\s*\S/.test(got.raw) ? await page.opens(got).catch(() => null) : null;
    if (mine !== turn) return;
    now = {...got, does}; opens.hidden = !does; runs.hidden = !!got.framed || !!got.w.agent; comments.hidden = !page.may(got.w);
    row.hidden = opens.hidden && runs.hidden && comments.hidden;
    if (row.hidden) return;
    const box = got.field?.getBoundingClientRect(), {offsetWidth: width, offsetHeight: height} = row;
    // A field does not tell where its selection is: the buttons go to where the pointer was last, if that is in it.
    const [x, y] = !box ? [got.at.right, got.at.bottom] : pointer && pointer.x > box.left && pointer.x < box.right && pointer.y > box.top && pointer.y < box.bottom ? [pointer.x, pointer.y + 8] : [box.right, box.bottom - height - 8];
    row.style.left = Math.max(8, Math.min(innerWidth - width - 8, x - width / 2)) + 'px';
    row.style.top = Math.max(8, Math.min(innerHeight - height - 8, y + 6)) + 'px';
  };
  const look = async () => { const mine = ++turn, got = await selected(page).catch(() => null); if (mine === turn) await show(got); };
  const soon = () => { clearTimeout(late); late = setTimeout(look, 200); };
  document.addEventListener('selectionchange', () => { hide(); soon(); });
  addEventListener('pointerup', event => { pointer = {x: event.clientX, y: event.clientY}; if (!row.contains(event.target)) soon(); }, true);
  // On a phone the page scrolls as the keyboard goes, and the row stands at the bottom, beside no text.
  addEventListener('scroll', () => { if (PHONE.matches) soon(); else hide(); }, true);
  // The selection stays while one is pressed.
  row.onpointerdown = row.onmousedown = event => event.preventDefault();
  const does = go => () => { const it = now; hide(); if (it) go(it); };
  opens.onclick = does(it => it.does());
  runs.onclick = does(it => page.runs(it));
  comments.onclick = does(it => { getSelection().removeAllRanges(); page.comments(it); });
  return show;
}
