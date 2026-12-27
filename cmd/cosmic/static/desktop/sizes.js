// In a field that text is typed in, a press on what is selected selects more: the next larger piece of the text around it, and after the largest the word again. A press
// elsewhere inside it selects the word there. What a piece is, cosmic says (cmd/cosmic/tabos/pieces.tl), by the sizes that the person's open.tl names and its own. On text that is
// only read, a press moves the light: light.js.

/** How much of a text on each side of a selection is looked at. */
const NEAR = 50_000;
/** How far from the last press one is still at the same place, and how far it may move. */
const SAME = {touch: 26, mouse: 8}, STILL = 10;

/** The place `at` in `text`, or the one before it where a character of two units stands there. */
const whole = (text, at) => /[\uDC00-\uDFFF]/.test(text[at] ?? '') ? at - 1 : at;

/** Has presses in the editors of `desk` select. `sizes({before, left, right, after})` gives the piece, [start, stop], that is the next one from `left` and `right`, which are
 *  selected, on both sides of the place of the press. */
export function sizing(desk, sizes) {
  let last = null, turn = 0, down = null;
  /** Selects from what `was` selected in `field` before the press, `{start, stop}`. */
  const press = async (field, was, {x, y}, near) => {
    const {value: text, selectionStart, selectionEnd} = field, mine = ++turn, again = last?.field === field && last.start === was.start && last.stop === was.stop ? last : null;
    // A selection of the person's own grows wherever the press is in it.
    const same = !again || Math.hypot(x - again.x, y - again.y) < near, at = same && again ? again.at : selectionStart, start = same ? was.start : at, stop = same ? was.stop : at;
    const from = whole(text, Math.max(0, start - NEAR)), to = whole(text, Math.min(text.length, stop + NEAR)), place = Math.min(stop, Math.max(start, at));
    const {piece} = await sizes({before: text.slice(from, start), left: text.slice(start, place), right: text.slice(place, stop), after: text.slice(stop, to)});
    if (mine !== turn || !piece || field.value !== text || field.selectionStart !== selectionStart || field.selectionEnd !== selectionEnd) return;
    last = {field, at: place, start: from + piece[0], stop: from + piece[1], ...(same && again ? {x: again.x, y: again.y} : {x, y})};
    field.setSelectionRange(last.start, last.stop);
  };
  for (const what of ['keydown', 'input']) desk.addEventListener(what, () => { turn++; }, true);
  // A press moves the caret, so what was selected is read first.
  desk.addEventListener('pointerdown', event => {
    const {target, clientX: x, clientY: y} = event;
    turn++; down = null;
    if (!target.matches?.('.editor textarea') || event.button || event.shiftKey || event.ctrlKey || event.metaKey || event.altKey || target.selectionEnd <= target.selectionStart) return;
    down = {x, y, was: {start: target.selectionStart, stop: target.selectionEnd}};
  }, true);
  desk.addEventListener('click', event => {
    const it = down, {clientX: x, clientY: y, target} = event; down = null;
    // A double click and a triple one are the browser's.
    if (!it || event.detail > 1 || Math.hypot(x - it.x, y - it.y) > STILL) return;
    // Chromium puts the caret into what was selected only after the click, and leaves a field as it is after a tap there: its place is then the first letter selected.
    setTimeout(() => {
      const {selectionStart: at, selectionEnd: stop} = target, left = at === it.was.start && stop === it.was.stop;
      if (at >= it.was.start && at <= it.was.stop && (left || at === stop)) press(target, it.was, {x, y}, event.pointerType === 'mouse' ? SAME.mouse : SAME.touch).catch(() => {});
    });
  });
}
