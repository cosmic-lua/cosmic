// A press on what is selected selects more: the next larger piece of the text around it, and after the largest the word again. A press elsewhere inside it
// selects the word there. What a piece is, cosmic says (cmd/cosmic/tabos/pieces.tl), by the sizes that the person's open.tl names and its own. On a touch screen
// a tap on text that is only read selects its word first; elsewhere a double click does, as the browser has it, and in a terminal or a field a long press.
import {place_of} from './comment.js';

/** How much of a text on each side of a selection is looked at. */
const NEAR = 50_000, BLOCKS = 'p, li, td, th, tr, pre, h1, h2, h3, h4, h5, h6, blockquote, .part, .theirs, .mine', ROWS = 'li, td, th, tr, .part';
/** How far from the last press one is still at the same place, how far a finger may move in a tap, and from how far beside the text it is a tap on it. */
const SAME = {touch: 26, mouse: 8}, STILL = 10, BESIDE = 12, TAP_MS = 320, ROLLS_MS = 120;
/** What a press has something else to do on. */
const TAKES = 'a, button, input, select, summary, label, video, audio, canvas, [contenteditable], [role="button"]';

/** The text of `root`, with an end of line between two blocks, which a page draws and no letter says, and which text of the page stands where in it. */
function laid(root) {
  const parts = [], walk = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let text = '', block = null;
  while (walk.nextNode()) {
    const {currentNode: node} = walk, now = node.parentElement.closest(BLOCKS);
    // What only sets the lines of the page's source apart is not seen.
    if (!node.data || (!node.data.trim() && node.parentElement.matches('ul, ol, table, tbody, thead, tr, blockquote, .page'))) continue;
    if (block && now !== block && !text.endsWith('\n')) text += now?.matches(ROWS) && block.matches(ROWS) ? '\n' : '\n\n';
    block = now ?? block; parts.push({node, at: text.length}); text += node.data;
  }
  return {text, parts};
}

/** The place `at` in `text`, or the one before it where a character of two units stands there. */
const whole = (text, at) => /[\uDC00-\uDFFF]/.test(text[at] ?? '') ? at - 1 : at;

/** The text around the point `x`, `y`: {root, text, at, start, stop, picks(start, stop), still()}, or null where none is there. `start` to `stop` is what is selected in it, `at` the place of the point, and `still` says whether the text and the selection are as they were. */
function text_at(target, x, y) {
  if (target.matches?.('textarea')) {
    const {value: text, selectionStart: start, selectionEnd: stop} = target;
    return {root: target, text, at: start, start, stop, picks: (start, stop) => target.setSelectionRange(start, stop), still: () => target.value === text && target.selectionStart === start && target.selectionEnd === stop};
  }
  const root = place_of(target), caret = root && document.caretPositionFromPoint?.(x, y), old = root && !caret ? document.caretRangeFromPoint?.(x, y) : null;
  const node = caret?.offsetNode ?? old?.startContainer, offset = caret?.offset ?? old?.startOffset;
  if (node?.nodeType !== 3 || !root.contains(node)) return null;
  // Beside a line, the browser names its nearest letter.
  const near = document.createRange(); near.setStart(node, Math.max(0, offset - 1)); near.setEnd(node, Math.min(node.length, offset + 1));
  if (![...near.getClientRects()].some(one => x > one.left - BESIDE && x < one.right + BESIDE && y > one.top - BESIDE && y < one.bottom + BESIDE)) return null;
  const {text, parts} = laid(root), of = one => parts.find(({node}) => node === one)?.at, at = of(node), chosen = getSelection(), range = chosen.rangeCount && !chosen.isCollapsed ? chosen.getRangeAt(0) : null;
  if (at === undefined) return null;
  const {anchorNode, anchorOffset, focusNode, focusOffset} = chosen, inside = range ? parts.filter(({node}) => range.intersectsNode(node)) : [], first = inside[0], last = inside.at(-1);
  return {
    still: () => chosen.anchorNode === anchorNode && chosen.anchorOffset === anchorOffset && chosen.focusNode === focusNode && chosen.focusOffset === focusOffset,
    root, text, at: at + offset, start: first ? first.at + (first.node === range.startContainer ? range.startOffset : 0) : 0, stop: last ? last.at + (last.node === range.endContainer ? range.endOffset : last.node.length) : 0,
    picks: (start, stop) => {
      const from = parts.findLast(({at}) => at <= start), to = parts.findLast(({at}) => at < stop);
      if (from?.node.isConnected && to?.node.isConnected) getSelection().setBaseAndExtent(from.node, Math.min(start - from.at, from.node.length), to.node, Math.min(stop - to.at, to.node.length));
    },
  };
}

/** Has presses in `desk` select. `sizes({before, left, right, after, prose})` gives the piece, [start, stop], that is the next one from `left` and `right`, which are
 *  selected, on both sides of the place of the press; or for none selected the smallest one there. */
export function sizing(desk, sizes) {
  let last = null, turn = 0;
  /** Selects from what `was` selected before the press, `{start, stop}`, or the piece at the place. */
  const press = async (there, was, {x, y}, near) => {
    const {root, text} = there, mine = ++turn, again = was && last?.root === root && last.start === was.start && last.stop === was.stop ? last : null;
    // A selection of the person's own grows wherever the press is in it.
    const same = was && (!again || Math.hypot(x - again.x, y - again.y) < near), at = same && again ? again.at : there.at, start = same ? was.start : at, stop = same ? was.stop : at;
    const from = whole(text, Math.max(0, start - NEAR)), to = whole(text, Math.min(text.length, stop + NEAR)), place = Math.min(stop, Math.max(start, at));
    const {piece} = await sizes({before: text.slice(from, start), left: text.slice(start, place), right: text.slice(place, stop), after: text.slice(stop, to), prose: root.matches('.page, .theirs, .mine')});
    if (mine !== turn || !piece || !there.still()) return;
    last = {root, at: place, start: from + piece[0], stop: from + piece[1], ...(same && again ? {x: again.x, y: again.y} : {x, y})};
    there.picks(last.start, last.stop);
  };
  const inside = ({at, start, stop}) => stop > start && at >= start && at <= stop;
  let down = null, rolled = -Infinity, taps = Promise.resolve();
  for (const what of ['keydown', 'input']) desk.addEventListener(what, () => { turn++; }, true);
  desk.addEventListener('scroll', event => { rolled = event.timeStamp; }, {capture: true, passive: true});
  const starts = (event, {clientX: x, clientY: y}, field) => {
    // A press on a field moves its caret, so what was selected there is read first.
    down = event.target.closest?.(TAKES) ? null : {x, y, time: event.timeStamp, target: event.target, was: field && event.target.selectionEnd > event.target.selectionStart ? {start: event.target.selectionStart, stop: event.target.selectionEnd} : null};
  };
  // The finger: iOS makes no click of the second of two quick taps, and would drop the selection, so the tap is taken as the finger goes up.
  desk.addEventListener('touchstart', event => { if (event.target.matches?.('.editor textarea')) return; down = null; if (event.touches.length === 1 && event.timeStamp - rolled > ROLLS_MS) starts(event, event.touches[0]); }, {passive: true});
  desk.addEventListener('touchend', event => {
    if (event.target.matches?.('.editor textarea')) return;
    const it = down, [{clientX: x, clientY: y}] = event.changedTouches; down = null;
    if (!it || !event.cancelable || event.timeStamp - it.time > TAP_MS || Math.hypot(x - it.x, y - it.y) > STILL) return;
    const there = text_at(it.target, x, y), on = there && inside(there);
    // A tap in a terminal opens the keyboard, or offers what a name is for.
    if (!there || (!on && it.target.closest('.term'))) return;
    event.preventDefault();
    // iOS shows no selection beside a field that has the focus.
    if (document.activeElement?.matches('input, textarea')) document.activeElement.blur();
    // One of two quick taps waits for the other, as it begins from what that one selected.
    taps = taps.then(() => { const now = text_at(it.target, x, y); return now && press(now, inside(now) ? now : null, {x, y}, SAME.touch); }).catch(() => {});
  });
  // The mouse, and any press in a field.
  desk.addEventListener('pointerdown', event => {
    const field = event.target.matches?.('.editor textarea');
    if (event.pointerType !== 'mouse' && !field) return;
    down = null; if (event.pointerType === 'mouse') turn++;
    if (event.button || event.shiftKey || event.ctrlKey || event.metaKey || event.altKey) return;
    starts(event, event, field);
    if (down && !field && !getSelection().isCollapsed) { const there = text_at(event.target, event.clientX, event.clientY); down.was = there && inside(there) ? {start: there.start, stop: there.stop} : null; }
  }, true);
  desk.addEventListener('click', event => {
    const it = down, {clientX: x, clientY: y} = event; down = null;
    // A double click and a triple one are the browser's.
    if (!it?.was || event.detail > 1 || Math.hypot(x - it.x, y - it.y) > STILL) return;
    const {target} = event;
    // Chromium puts the caret into what was selected only after the click, and leaves a field as it is after a tap there: its place is then the first letter selected.
    setTimeout(() => {
      const there = text_at(target, x, y), left = there?.start === it.was.start && there.stop === it.was.stop;
      if (there && there.at >= it.was.start && there.at <= it.was.stop && (left || there.start >= there.stop)) press(there, it.was, {x, y}, event.pointerType === 'mouse' ? SAME.mouse : SAME.touch).catch(() => {});
    });
  });
}
