// Find in the window in front: Cmd-F, or Ctrl-F, or the button in its title bar. The matches are marked by the browser's own highlight
// API, so nothing in the window is another for it, and what is out of sight (`content-visibility`) is found as well, and so are the notes
// of the pen on the text of a terminal (marks.js).
import {made as el} from './dom.js';
import {PHONE} from './phone.js';

export const MAC = /Mac|iP(hone|ad|od)/.test(navigator.platform);

/** Looks for words in `root`, and tells `says({count, now, more})` how many there are, and which of them is the one shown, from 1.
 *  It stands on nothing outside of it, as its text also goes into the frame of a page (frame.html), which has no other code of ours.
 *  `moved()` is called once it has scrolled. */
export function finder(root, says, moved = () => {}) {
  const MOST = 50_000, AGAIN_MS = 200, BLOCK = /^(address|article|aside|blockquote|br|button|dd|details|div|dl|dt|fieldset|figcaption|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|summary|table|td|text|th|tr|ul)$/;
  const NOT = 'script, style, template, noscript, textarea, select, option, iframe, svg:not(.marks, .marks *), #ask, [hidden]', APART = '\0';
  let query = '', marks = [], places = [], now = -1, waits = null;
  const paint = (name, ranges) => { if (self.CSS?.highlights) { if (ranges.length) CSS.highlights.set(name, new Highlight(...ranges)); else CSS.highlights.delete(name); } };
  /** Whether the person could come to see what is in `node`, by a scroll or by a press on a summary. */
  const seen = node => !node.checkVisibility || node.checkVisibility({visibilityProperty: true}) || !!node.closest('details:not([open])');
  /** The text of all, and where each piece of it stands. */
  const read = () => {
    const walk = document.createTreeWalker(root, 5, node => node.nodeType === 3 ? 1 : node.matches(NOT) ? 2 : 1), pieces = [], blocks = new Map();
    const block = node => { let at = blocks.get(node); if (!at) { at = node === root || BLOCK.test(node.localName) ? node : block(node.parentElement ?? root); blocks.set(node, at); } return at; };
    let text = '', last = null;
    for (let node; (node = walk.nextNode());) {
      if (node.nodeType === 1) { if (node.localName === 'br') last = null; continue; }
      const at = block(node.parentElement ?? root);
      if (at !== last) text += APART;
      last = at; pieces.push({node, from: text.length}); text += node.data;
    }
    return {text, pieces};
  };
  const rect = mark => { const range = document.createRange(); range.setStart(mark.startContainer, mark.startOffset); range.setEnd(mark.endContainer, mark.endOffset); return range.getBoundingClientRect(); };
  /** The parts of the page that `node` is scrolled in, the inner one first. */
  const scrolls = node => {
    const all = [];
    for (let one = node.parentElement; one; one = one.parentElement) {
      const top = one === document.documentElement;
      if (top ? root === document.documentElement : (one.scrollHeight > one.clientHeight || one.scrollWidth > one.clientWidth) && /auto|scroll/.test(getComputedStyle(one).overflow)) all.push(one);
      if (one === root) break;
    }
    return all;
  };
  /** Where a scrolled part is seen. */
  const view = one => { if (one === document.documentElement) return {left: 0, top: 0, right: innerWidth, bottom: innerHeight}; const {left, top} = one.getBoundingClientRect(); return {left, top, right: left + one.clientWidth, bottom: top + one.clientHeight}; };
  const reveal = async () => {
    const mark = marks[now];
    if (!mark) return;
    for (let one = mark.startContainer.parentElement; one && one !== root; one = one.parentElement) if (one.localName === 'details') one.open = true;
    // What comes in sight may be higher than it was held to be, so it is looked at again.
    for (let times = 3; times && mark === marks[now] && mark.startContainer.isConnected; times--) {
      for (const one of scrolls(mark.startContainer)) {
        const {left, top, right, bottom} = view(one), at = rect(mark);
        if (at.top < top + 4 || at.bottom > bottom - 4) one.scrollTop += (at.top + at.bottom - top - bottom) / 2;
        if (at.left < left || at.right > right) one.scrollLeft += at.left - (left + right) / 2;
      }
      moved();
      await new Promise(requestAnimationFrame);
    }
  };
  /** The first match that is in sight, or comes after that, or else the last. They stand one below the other, so half of them is passed over at a time. */
  const near = () => {
    if (!marks.length) return -1;
    const [one] = scrolls(marks[0].startContainer), top = one ? view(one).top : 0;
    // The notes of the pen come after all text, wherever they lie.
    const notes = marks.findIndex(mark => mark.startContainer.parentElement?.closest('.marks')), below = mark => rect(mark).bottom > top;
    let from = 0, to = notes < 0 ? marks.length - 1 : Math.max(notes - 1, 0);
    while (from < to) { const half = (from + to) >> 1; if (below(marks[half])) to = half; else from = half + 1; }
    if (notes >= 0) for (let at = notes; at < marks.length; at++) if (below(marks[at]) && (!below(marks[from]) || rect(marks[at]).top < rect(marks[from]).top)) from = at;
    return from;
  };
  const tell = () => { paint('found', marks); paint('found-now', marks.slice(now, now + 1)); says({count: marks.length, now: now + 1, more: marks.length === MOST}); };
  const look = () => {
    clearTimeout(waits); waits = null;
    const was = marks[now], was_at = places[now], {text, pieces} = query.trim() ? read() : {text: '', pieces: []};
    marks = []; places = [];
    let at = 0, from = null;
    // A space of the page may be the end of a line in its source.
    const what = new RegExp(query.trim().split(/\s+/).map(word => word.replace(/[\\^$.*+?()[\]{}|/]/g, '\\$&')).join('\\s+'), 'giu'), shown = new Map();
    const place = offset => { while (at + 1 < pieces.length && pieces[at + 1].from <= offset) at++; return [pieces[at].node, offset - pieces[at].from]; };
    if (pieces.length) for (const {index, 0: {length}} of text.matchAll(what)) {
      const [node, start] = place(index), [last, end] = place(index + length - 1), parent = node.parentElement ?? root;
      if (!shown.has(parent)) shown.set(parent, seen(parent));
      if (!shown.get(parent)) continue;
      places.push(index);
      if (marks.push(new StaticRange({startContainer: node, startOffset: start, endContainer: last, endOffset: end + 1})) === MOST) break;
    }
    // The one that was shown stays so, or the next one after it. Text before it may have come or gone; where its own did, it is
    // looked for at the same distance from the start.
    if (was) { const piece = pieces.find(({node}) => node === was.startContainer), least = piece ? piece.from + was.startOffset : was_at; from = places.findIndex(place => place >= least); }
    now = from === null ? near() : from < 0 ? marks.length - 1 : from;
    tell();
  };
  // Only new text is looked at again. That scrolls nothing.
  const watch = new MutationObserver(all => { if (query && all.some(({target, addedNodes, removedNodes}) => ![target, addedNodes[0], removedNodes[0]].some(one => one?.matches?.('.light')))) waits ??= setTimeout(look, AGAIN_MS); });
  watch.observe(root, {childList: true, characterData: true, subtree: true});
  return {
    look(text) { query = text; look(); reveal(); },
    go(step) { if (waits !== null) look(); if (!marks.length) return; now = (now + step + marks.length) % marks.length; tell(); reveal(); },
    /** Ends it, and gives the match that was shown. */
    drop() { const mark = marks[now]; watch.disconnect(); clearTimeout(waits); query = ''; marks = []; paint('found', []); paint('found-now', []); return mark; },
  };
}

/** The bar in which the person says what to find. `front()` gives the window in front, whose `finds(says)` looks in it in a way of
 *  its own, and may give null where nothing can be found; `finder` looks in all others. A page in a frame (`w.framed`) looks by itself,
 *  so its scripts can learn the words: it gets those alone that the person types while it is there. Words that an app gave, or that were
 *  typed for the page before, are `held`: neither the page nor any key but Enter in the field has them looked for.
 *  `all(text)` looks everywhere: Shift with the same keys. */
export function finding(front, all) {
  const bar = el('search', {className: 'find'}), field = el('input', {type: 'text', placeholder: 'Find', ariaLabel: 'Find in this window', spellcheck: false, autocapitalize: 'off', autocomplete: 'off', enterKeyHint: 'search'});
  const count = el('span', {className: 'count'}), before = el('button', {textContent: '↑', ariaLabel: 'The one before'}), next = el('button', {textContent: '↓', ariaLabel: 'The next one'}), wide = el('button', {textContent: 'Everywhere', title: 'Search all windows and files'}), done = el('button', {textContent: '×', ariaLabel: 'Close'});
  field.setAttribute('autocorrect', 'off'); count.setAttribute('role', 'status'); bar.append(field, count, before, next, wide, done);
  let at = null, looks = null, back = null, held = false;
  const look = () => { held = false; looks?.look(field.value); };
  const hold = () => { held = !!field.value.trim(); before.disabled = next.disabled = true; count.textContent = held ? 'Enter finds it' : ''; };
  const says = ({count: many, now, more, other}) => {
    // The frame shows another page.
    if (other) return hold();
    if (held) return;
    count.textContent = !field.value.trim() ? '' : many ? `${now} of ${many}${more ? '+' : ''}` : 'None'; before.disabled = next.disabled = !many;
  };
  const close = () => {
    if (!at) return;
    const {w} = at, had = bar.contains(document.activeElement);
    looks?.drop(had); bar.remove(); at = looks = null;
    // The keys go where they went before.
    if (had) (back?.isConnected ? back : w.terminal?.input)?.focus({preventScroll: true});
  };
  const open = (w, text) => {
    if (at?.w !== w) {
      const {activeElement} = document;
      close();
      back = activeElement; at = {w}; held = false; looks = w.finds ? w.finds(says) : finder(w.body, says);
      w.node.append(bar);
      if (w.framed) field.value = '';
    }
    if (text !== undefined) field.value = text;
    if (!PHONE.matches || text === undefined) { field.focus({preventScroll: true}); field.select(); }
    says({count: 0, now: 0});
    if (looks && w.framed && text) hold(); else if (looks) { if (!held) look(); } else { count.textContent = 'This page cannot be searched'; }
  };
  const go = step => { if (held) field.focus({preventScroll: true}); else looks?.go(step); };
  field.oninput = () => { if (held) hold(); else look(); };
  before.onclick = () => go(-1); next.onclick = () => go(1); done.onclick = close;
  const everywhere = () => { const text = at ? field.value.trim() : ''; close(); all(text); };
  wide.onclick = everywhere;
  bar.onkeydown = event => {
    if (event.key === 'Enter' && event.target === field && !event.isComposing) { event.preventDefault(); if (!held) go(event.shiftKey ? -1 : 1); else if (!event.repeat) look(); }
    if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); close(); }
  };
  addEventListener('keydown', event => {
    // On a Mac, Ctrl-F is a step of the caret.
    if (event.altKey || !(MAC ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey)) return;
    const key = (/^[a-z]$/i.test(event.key) ? event.key : event.code.replace(/^Key/, '')).toLowerCase(), w = front();
    if (key === 'f' && w) { event.preventDefault(); event.stopPropagation(); if (event.shiftKey) everywhere(); else open(w); }
    if (key === 'g' && at) { event.preventDefault(); event.stopPropagation(); go(event.shiftKey ? -1 : 1); }
  }, true);
  return {open, /** Tells it that the window `w` is closed. */ gone: w => { if (at?.w === w) close(); }};
}
