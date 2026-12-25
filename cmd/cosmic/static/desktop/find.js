// Find in the window in front: Cmd-F, or Ctrl-F, or the button in its title bar. The matches are marked by the browser's own highlight
// API, so nothing in the window is another for it, and what is out of sight (`content-visibility`) is found as well.
import {PHONE} from './phone.js';

const MAC = /Mac|iP(hone|ad|od)/.test(navigator.platform);

/** Looks for words in `root`, and tells `says({count, now, more})` how many there are, and which of them is the one shown, from 1.
 *  It stands on nothing outside of it, as its text also goes into the frame of a page (frame.html), which has no other code of ours.
 *  `moved()` is called once it has scrolled. */
export function finder(root, says, moved = () => {}) {
  const MOST = 10_000, AGAIN_MS = 200, BLOCK = /^(address|article|aside|blockquote|br|button|dd|details|div|dl|dt|fieldset|figcaption|figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|summary|table|td|th|tr|ul)$/;
  const NOT = 'script, style, template, noscript, textarea, select, option, iframe, svg, #ask, [hidden]', APART = '\0';
  let query = '', marks = [], now = -1, waits = null;
  const paint = (name, ranges) => { if (self.CSS?.highlights) { if (ranges.length) CSS.highlights.set(name, new Highlight(...ranges)); else CSS.highlights.delete(name); } };
  /** Whether the person could come to see what is in `node`, by a scroll or by a press on a summary. */
  const seen = node => !node.checkVisibility || node.checkVisibility() || !!node.closest('details:not([open])');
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
    let from = 0, to = marks.length - 1;
    while (from < to) { const half = (from + to) >> 1; if (rect(marks[half]).bottom > top) to = half; else from = half + 1; }
    return from;
  };
  const tell = () => { paint('found', marks); paint('found-now', marks.slice(now, now + 1)); says({count: marks.length, now: now + 1, more: marks.length === MOST}); };
  const look = () => {
    clearTimeout(waits); waits = null;
    const was = marks[now], {text, pieces} = query.trim() ? read() : {text: '', pieces: []};
    marks = [];
    let at = 0, from = null;
    // A space of the page may be the end of a line in its source.
    const what = new RegExp(query.trim().split(/\s+/).map(word => word.replace(/[\\^$.*+?()[\]{}|/]/g, '\\$&')).join('\\s+'), 'giu'), shown = new Map();
    const place = offset => { while (at + 1 < pieces.length && pieces[at + 1].from <= offset) at++; return [pieces[at].node, offset - pieces[at].from]; };
    if (pieces.length) for (const {index, 0: {length}} of text.matchAll(what)) {
      const [node, start] = place(index), [last, end] = place(index + length - 1), parent = node.parentElement ?? root;
      if (!shown.has(parent)) shown.set(parent, seen(parent));
      if (!shown.get(parent)) continue;
      if (marks.push(new StaticRange({startContainer: node, startOffset: start, endContainer: last, endOffset: end + 1})) === MOST) break;
    }
    // The one that was shown stays so, or the next one after it.
    if (was) { const piece = pieces.findIndex(({node}) => node === was.startContainer), order = new Map(pieces.map(({node}, i) => [node, i])); if (piece >= 0) from = marks.findIndex(mark => { const i = order.get(mark.startContainer); return i > piece || (i === piece && mark.startOffset >= was.startOffset); }); }
    now = from === null ? near() : from < 0 ? marks.length - 1 : from;
    tell();
  };
  // Only new text is looked at again. That scrolls nothing.
  const watch = new MutationObserver(() => { if (query) waits ??= setTimeout(look, AGAIN_MS); });
  watch.observe(root, {childList: true, characterData: true, subtree: true});
  return {
    look(text) { query = text; look(); reveal(); },
    go(step) { if (waits !== null) look(); if (!marks.length) return; now = (now + step + marks.length) % marks.length; tell(); reveal(); },
    /** Ends it, and gives the match that was shown. */
    drop() { const mark = marks[now]; watch.disconnect(); clearTimeout(waits); query = ''; marks = []; paint('found', []); paint('found-now', []); return mark; },
  };
}

/** The bar in which the person says what to find. `front()` gives the window in front, whose `finds(says)` looks in it in a way of
 *  its own, and may give null where nothing can be found; `finder` looks in all others. */
export function finding(front) {
  const el = (name, more) => Object.assign(document.createElement(name), more);
  const bar = el('search', {className: 'find'}), field = el('input', {type: 'text', placeholder: 'Find', ariaLabel: 'Find in this window', spellcheck: false, autocapitalize: 'off', autocomplete: 'off', enterKeyHint: 'search'});
  const count = el('span', {className: 'count'}), before = el('button', {textContent: '↑', ariaLabel: 'The one before'}), next = el('button', {textContent: '↓', ariaLabel: 'The next one'}), done = el('button', {textContent: '×', ariaLabel: 'Close'});
  field.setAttribute('autocorrect', 'off'); count.setAttribute('role', 'status'); bar.append(field, count, before, next, done);
  let at = null, looks = null, back = null;
  const says = ({count: all, now, more}) => { count.textContent = !field.value.trim() ? '' : all ? `${now} of ${all}${more ? '+' : ''}` : 'None'; before.disabled = next.disabled = !all; };
  const close = () => {
    if (!at) return;
    const {w} = at, had = bar.contains(document.activeElement);
    looks?.drop(); bar.remove(); at = looks = null;
    // The keys go where they went before.
    if (had) (back?.isConnected ? back : w.terminal?.input)?.focus({preventScroll: true});
  };
  const open = (w, text) => {
    if (at?.w !== w) {
      const {activeElement} = document;
      close();
      back = activeElement; at = {w}; looks = w.finds ? w.finds(says) : finder(w.body, says);
      w.node.append(bar);
    }
    if (text !== undefined) field.value = text;
    if (!PHONE.matches || text === undefined) { field.focus({preventScroll: true}); field.select(); }
    says({count: 0, now: 0});
    if (looks) looks.look(field.value); else { count.textContent = 'This page cannot be searched'; }
  };
  field.oninput = () => looks?.look(field.value);
  before.onclick = () => looks?.go(-1); next.onclick = () => looks?.go(1); done.onclick = close;
  bar.onkeydown = event => {
    if (event.key === 'Enter' && event.target === field && !event.isComposing) { event.preventDefault(); looks?.go(event.shiftKey ? -1 : 1); }
    if (event.key === 'Escape') { event.preventDefault(); event.stopPropagation(); close(); }
  };
  addEventListener('keydown', event => {
    // On a Mac, Ctrl-F is a step of the caret.
    if (event.altKey || !(MAC ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey)) return;
    const key = event.key.toLowerCase(), w = front();
    if (key === 'f' && !event.shiftKey && w) { event.preventDefault(); event.stopPropagation(); open(w); }
    if (key === 'g' && at) { event.preventDefault(); event.stopPropagation(); looks?.go(event.shiftKey ? -1 : 1); }
  }, true);
  return {open, /** Tells it that the window `w` is closed. */ gone: w => { if (at?.w === w) close(); }};
}
