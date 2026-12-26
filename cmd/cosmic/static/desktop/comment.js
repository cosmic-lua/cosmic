// A remark on words that are selected, in a talk, a file or a terminal: a button beside them puts the words above the message
// that the person writes, with the place where they stand. `LINE | comment WORDS` in a terminal does so with what the line prints.
const WORDS_MOST = 1500, NAME_MOST = 120;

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

/** What is selected, and where it is from: `{words, from, w, at}`, or null. `page` tells of the windows. */
async function selected(page) {
  const field = document.activeElement, chosen = getSelection();
  if (field?.matches?.('.editor textarea') && field.selectionEnd > field.selectionStart) {
    const {selectionStart: start, selectionEnd: end, value} = field, w = page.holds(field);
    if (!w || !value.slice(start, end).trim()) return null;
    return {words: page.bare(value.slice(start, end)), from: `${JSON.stringify(w.key.replace(/^edit /, ''))}, ${lines(value, start, end)}`, w, at: null, field};
  }
  if (!chosen.rangeCount || chosen.isCollapsed) return null;
  const range = chosen.getRangeAt(0), of = node => (node.nodeType === 1 ? node : node.parentElement)?.closest('.theirs, .mine, .page, .text, .term, .window > .body');
  const within = of(range.startContainer), w = within && page.holds(within), words = chosen.toString();
  // Words of two messages, or of two windows, have no one place.
  if (!w || of(range.endContainer) !== within || !words.trim()) return null;
  const all = range.getClientRects(), at = all[all.length - 1] ?? range.getBoundingClientRect(), said = from => ({words: page.bare(words), from, w, at});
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

/** Puts the button beside each selection. `page` has `holds(node)`, the window around it; `bare(text)`, with no keys in it;
 *  `chat(w)`, the window of the talk that takes a remark on `w`,
 *  which it opens where there is none; `may(w)`, whether one can; and `front(w)`. */
export function commenting(page) {
  const button = document.createElement('button');
  Object.assign(button, {id: 'comment', textContent: 'Comment', hidden: true}); document.body.append(button);
  let pointer = null, turn = 0, late, now = null;
  const look = async () => {
    const mine = ++turn, got = await selected(page).catch(() => null);
    if (mine !== turn) return;
    now = got && page.may(got.w) ? got : null; button.hidden = !now;
    if (!now) return;
    const box = got.field?.getBoundingClientRect(), {offsetWidth: width, offsetHeight: height} = button;
    // A field does not tell where its selection is: the button goes to where the pointer was last, if that is in it.
    const [x, y] = !box ? [got.at.right, got.at.bottom] : pointer && pointer.x > box.left && pointer.x < box.right && pointer.y > box.top && pointer.y < box.bottom ? [pointer.x, pointer.y + 8] : [box.right, box.bottom - height - 8];
    button.style.left = Math.max(8, Math.min(innerWidth - width - 8, x - width / 2)) + 'px';
    button.style.top = Math.max(8, Math.min(innerHeight - height - 8, y + 6)) + 'px';
  };
  const soon = () => { clearTimeout(late); late = setTimeout(look, 200); };
  document.addEventListener('selectionchange', () => { if (!button.hidden) { button.hidden = true; now = null; } turn++; soon(); });
  addEventListener('pointerup', event => { pointer = {x: event.clientX, y: event.clientY}; if (event.target !== button) soon(); }, true);
  addEventListener('scroll', () => { button.hidden = true; now = null; turn++; }, true);
  // The selection stays while it is pressed.
  button.onpointerdown = event => event.preventDefault(); button.onmousedown = event => event.preventDefault();
  button.onclick = () => {
    const it = now; button.hidden = true; now = null;
    const w = it && page.chat(it.w);
    if (!w) return;
    getSelection().removeAllRanges(); page.front(w); w.chat.quote(it);
  };
}
