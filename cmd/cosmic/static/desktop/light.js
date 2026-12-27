// The light: one piece of the text in the window in front is lit, so that a remark always has a place, with nothing selected. A scroll moves it, from the first line
// at the top to the last one at the end. A press elsewhere has it jump there, and a press on it goes from the block to the line, the word, and the block again. Which
// pieces a text has, cosmic says (cmd/cosmic/tabos/pieces.tl). Where new text comes at the end, in a terminal and a chat, it is out there until a scroll or a press.
// What is selected by hand counts before it.

/** What is not read as text: what the person types in, what the page draws, and what is folded. */
const NOT = '.live, .light, .wait, svg, button:not(.link, .name), summary, select, textarea, script, style, iframe, details:not([open]) > :not(summary), [hidden]';
const BLOCKS = 'p, li, tr, pre, h1, h2, h3, h4, h5, h6, dt, dd, blockquote, .page, .text, .theirs, .mine';
/** What a press has something else to do on. */
const TAKES = 'a, button, input, select, textarea, summary, label, video, audio, canvas, iframe, .types, .live, [contenteditable], [role="button"]';
/** How much text is asked for at once, and how far beside the text of a line a press is on it. */
const TILE = 16_000, BESIDE = 6;
/** How far a press may move, and how long a tap may last and has to come after a scroll. */
const STILL = 10, TAP_MS = 320, ROLLS_MS = 120;
/** For how long a press may keep the next one waiting. */
const LATE_MS = 5000;
/** After a press the light stands off its usual place: over how many pixels of scroll it goes back there. */
const BACK = 300;

const style = parent => { const {whiteSpace} = getComputedStyle(parent); return whiteSpace !== 'normal' && whiteSpace !== 'nowrap'; };
/** The place `at` in `text`, or the one before it where a character of two units stands there: cosmic is never given half of one. */
const whole = (text, at) => /[\uDC00-\uDFFF]/.test(text[at] ?? '') ? at - 1 : at;
/** The text of `root`: `text`, with a blank line between two blocks; `parts`, which text of the page stands where in it, and `tiles`, the stretches of it that are
 *  asked for at once, prose or not. */
function laid(root) {
  const parts = [], tiles = [], known = new Map(), about = parent => {
    let one = known.get(parent);
    if (!one) known.set(parent, one = {drawn: parent.checkVisibility(), block: parent.closest(BLOCKS), row: parent.closest('tr'), cell: parent.closest('td, th'), keeps: style(parent), rows: parent.matches('table, thead, tbody, tr, ul, ol'), prose: !parent.closest('pre') && !!parent.closest('.page, .theirs, .mine')});
    return one;
  };
  let text = '', last = null;
  for (const top of root.matches('.term') ? [root] : root.querySelectorAll('.page, .text')) {
    const walk = document.createTreeWalker(top, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, node => node.nodeType === 1 ? (node.matches(NOT) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_SKIP) : NodeFilter.FILTER_ACCEPT);
    while (walk.nextNode()) {
      const {currentNode: node} = walk, {data} = node, now = about(node.parentElement);
      // What only sets the lines of the page's source apart is not seen.
      if (!data || !now.drawn || (!now.keeps && !data.trim() && (now.rows || now.block !== last?.block || !now.block))) continue;
      if (last && now.block !== last.block) text += '\n\n'; else if (last && now.cell !== last.cell) text += '\t';
      if (!last || now.prose !== last.prose) { if (tiles.length) tiles.at(-1).to = text.length; tiles.push({from: text.length, prose: now.prose}); }
      last = now; parts.push({node, at: text.length}); text += now.keeps ? data : data.replace(/\s/g, ' ');
    }
  }
  if (tiles.length) tiles.at(-1).to = text.length;
  return {text, parts, of: new Map(parts.map(one => [one.node, one])), tiles: tiles.flatMap(({from, to, prose}) => {
    const out = [];
    // A long one is cut at the end of a line, if there is one, at the same place each time.
    while (to - from > 2 * TILE) { const end = text.slice(from + TILE, from + 2 * TILE).indexOf('\n') + 1, at = whole(text, from + TILE + (end || TILE)); out.push({from, to: at, prose}); from = at; }
    return [...out, {from, to, prose}];
  })};
}
/** The last of `all` that `is` holds for, where it holds for the first ones alone; -1 for none. */
function last_of(count, is) { let from = -1, to = count; while (to - from > 1) { const at = (from + to) >> 1; if (is(at)) from = at; else to = at; } return from; }

/** Lights the text of the window in front. `page` has `front()`, that window; `pieces({text, prose, name})`, the `blocks` and `lines` of a text; `less(...)`, the next smaller piece
 *  and the `name` at a place; and `pressed()`, told after a press and when another piece is lit. Gives `lit()`, what is lit now, or null: {range, words, name, pressed}, with `place`, the letter that was
 *  pressed, and `lines`, the whole lines it is in; `rests()`, once what was pressed is spoken of; and `anew()`, for other pieces. */
export function lighting(desk, page) {
  const layer = Object.assign(document.createElement('div'), {className: 'light', ariaHidden: 'true'}), states = new WeakMap(), asked = new Map();
  let rules = 0, here = null, stale = true, due = 0, turn = 0, pressing = false, seen = [];
  const range = document.createRange();
  const root_of = w => [...w?.body.querySelectorAll('.term, .app') ?? []].find(node => node.checkVisibility() && (node.matches('.term') || node.querySelector('.page, .text'))) ?? null;
  const ended = root => root.matches('.term, .told *');
  const chosen = () => { const now = getSelection(); return !now.isCollapsed && here?.root.contains(now.anchorNode); };
  const soon = () => { due ||= requestAnimationFrame(() => { due = 0; look().catch(() => {}); }); };

  // --- where the text is -------------------------------------------------------------------------
  const part_at = at => here.parts[Math.max(0, last_of(here.parts.length, i => here.parts[i].at <= at))];
  const spans = (from, to) => { const one = part_at(from), end = part_at(to - 1), out = document.createRange(); out.setStart(one.node, Math.min(one.node.length, from - one.at)); out.setEnd(end.node, Math.min(end.node.length, to - end.at)); return out; };
  /** The box of the first letter from `at` on, in the window; that of what holds it where the browser has not laid it out. */
  const box = at => {
    const letter = /\S/g; letter.lastIndex = at; const found = letter.exec(here.text)?.index;
    if (found === undefined) return null;
    const {node, at: from} = part_at(found); range.setStart(node, found - from); range.setEnd(node, Math.min(node.length, found - from + 1));
    const all = [...range.getClientRects()].filter(({height}) => height); return Object.assign(all.findLast(({width}) => width) ?? all[0] ?? (node.parentElement.closest('.part') ?? node.parentElement).getBoundingClientRect(), {found});
  };
  /** The place in the text at a point of the window that the text itself is seen at, or -1. */
  const under = (x, y) => {
    const caret = document.caretPositionFromPoint?.(x, y), old = caret ? null : document.caretRangeFromPoint?.(x, y), part = here.of.get(caret?.offsetNode ?? old?.startContainer);
    return part ? whole(here.text, part.at + (caret?.offset ?? old.startOffset)) : -1;
  };
  /** The letter that stands at the height `y` of the window: as `y` goes down through a line, the letters of it from the first to the last. */
  const at_height = y => {
    const {text, root} = here, view = root.getBoundingClientRect(), at = under(view.left + 20, y), there = at < 0 ? null : box(at);
    // The browser finds a line at once; what it does not name, such as a gap between two or what is under another window, is looked for.
    if (there && there.top <= y && there.bottom >= y) { const last = Math.max(at + 1, under(view.right - 20, y)); return whole(text, there.found + Math.floor((y - there.top) / there.height * .99 * Math.max(0, last - there.found))); }
    const line = last_of(text.length, at => { const one = box(at); return !!one && one.bottom < y; }) + 1, one = box(line);
    if (!one) return here.last;
    const next = last_of(text.length, at => { const other = box(at); return !!other && other.bottom <= one.bottom + 2; }) + 1;
    return whole(text, one.found + Math.max(0, Math.floor(Math.min(.99, (y - one.top) / one.height) * (next - one.found))));
  };
  /** How the text stands in its window: how far it is scrolled, with what a short text is moved by a wheel or a finger that scrolls nothing, and how far it can be. */
  const stand = () => {
    const {root, state} = here, view = root.getBoundingClientRect(), zoom = view.height / root.offsetHeight || 1, high = root.clientHeight, top = root.scrollTop, most = Math.max(0, root.scrollHeight - high);
    const down = one => (one - view.top) / zoom + top, size = `${root.scrollHeight} ${root.clientWidth}`;
    if (here.size !== size) Object.assign(here, {size, first: down(box(0).top), end: down(box(here.last).bottom)});
    const {first, end} = here;
    const more = most < high && !ended(root) ? Math.max(40, (end - first) * 1.5 - most) : 0, at = top + Math.min(more, state.more), all = most + more, rest = most - top, part = high * .3;
    // From the first line at the top to the last one at the foot, and between them a little above the middle.
    const usual = !all ? first : most < high ? first + (end - first) * at / all : top + part + (top < part ? (first + 4 - part) * (1 - top / part) : rest < high - part ? (end - most - 4 - part) * (1 - rest / (high - part)) : 0);
    return {view, zoom, top, most, more, at, all, usual, first, end, down, up: one => (one - top) * zoom + view.top};
  };

  /** Has a text that scrolls a little reach its first line at the top and its last at the end by the scroll alone. */
  const follow = () => {
    const {state, root} = here, top = root.scrollTop, was = state.top; state.top = top;
    if (was === undefined || was === top) return;
    const {more, most} = stand();
    if (more) state.more = Math.max(0, Math.min(more, top < was ? state.more * top / was : more - (more - state.more) * (most - top) / Math.max(1, most - was)));
  };

  // --- what is lit -------------------------------------------------------------------------------
  /** The pieces of `tile`: where each begins and ends, one after another. */
  const pieces = ({from, to, prose}) => {
    const text = here.text.slice(from, to), {name} = here, key = `${prose} ${name}\n${text}`;
    if (asked.size > 100) asked.clear();
    if (!asked.has(key)) asked.set(key, page.pieces({text, prose, name}).catch(() => { asked.delete(key); return {blocks: [], lines: []}; }));
    return asked.get(key);
  };
  const tile_at = at => here.tiles[Math.max(0, last_of(here.tiles.length, i => here.tiles[i].from <= at))];
  /** The block, or the line, at the letter `at`, or the one nearest to it. */
  const piece = async (at, line) => {
    const tile = tile_at(at), {blocks, lines} = await pieces(tile), all = line ? lines : blocks, i = last_of(all.length / 2, i => tile.from + all[2 * i] <= at);
    const of = i => i < 0 || i >= all.length / 2 ? null : {from: tile.from + all[2 * i], to: tile.from + all[2 * i + 1]}, one = of(i), next = of(i + 1);
    return !one || (next && at >= one.to && next.from - at < at - one.to + 1) ? next : one;
  };
  const out = () => { layer.remove(); seen = []; };
  /** The part of the window's width that `node` is seen in, as wide code scrolls by itself. */
  const seen_in = node => { const inner = node.parentElement.closest('pre, table'), {left, right} = here.root.getBoundingClientRect(); if (!inner || inner.scrollWidth <= inner.clientWidth || getComputedStyle(inner).overflowX === 'visible') return [left, right]; const one = inner.getBoundingClientRect(); return [Math.max(left, one.left), Math.min(right, one.right)]; };
  function draw() {
    const {root, state: {unit, step}} = here, {view, zoom, down} = stand(), all = [], quoted = !!part_at(unit.from).node.parentElement.closest('blockquote');
    for (let i = here.parts.indexOf(part_at(unit.from)); i < here.parts.length && here.parts[i].at < unit.to; i++) {
      const {node, at} = here.parts[i]; range.setStart(node, Math.max(0, unit.from - at)); range.setEnd(node, Math.min(node.length, unit.to - at));
      const [from, to] = seen_in(node);
      for (const one of range.getClientRects()) {
        const left = Math.max(from, one.left), right = Math.min(to, one.right);
        if (right - left < 1) continue;
        const last = all.at(-1), now = {left: (left - view.left) / zoom + root.scrollLeft, right: (right - view.left) / zoom + root.scrollLeft, top: down(one.top), bottom: down(one.bottom)};
        // One box for a block, and else one for each line.
        if (last && (step === 0 || (now.top + now.bottom) / 2 < last.bottom)) for (const [side, most] of [['left', Math.min], ['top', Math.min], ['right', Math.max], ['bottom', Math.max]]) last[side] = most(last[side], now[side]); else all.push(now);
      }
    }
    const same = layer.parentNode === root && layer.classList.contains('block') === (step === 0) && layer.classList.contains('quoted') === quoted && JSON.stringify(all) === JSON.stringify(seen);
    seen = all;
    if (same) return;
    layer.classList.toggle('block', step === 0); layer.classList.toggle('quoted', quoted);
    layer.replaceChildren(...all.map(({left, right, top, bottom}) => { const one = document.createElement('i'); one.style.cssText = `left:${left}px;top:${top}px;width:${right - left}px;height:${bottom - top}px`; return one; }));
    if (layer.parentNode !== root) root.append(layer);
  }
  /** Reads the text in front anew where it changed, for a `press` or else to see what is lit. False where nothing is. */
  function read(press) {
    const w = page.front(), root = root_of(w);
    if (!root) { if (here) page.pressed(); here = null; out(); return false; }
    if (here?.root !== root) {
      stale = true; heights.disconnect(); heights.observe(root); for (const one of root.children) if (one !== layer) heights.observe(one);
      if (here) page.pressed();
    }
    const state = states.get(root) ?? {step: 0, unit: null, off: null, more: 0, pressed: false}; states.set(root, state);
    if (state.rules !== rules) { state.rules = rules; state.unit = null; }
    // At the end of a terminal nothing is lit, and what comes there is not read.
    const end = ended(root) && root.scrollHeight - root.clientHeight - root.scrollTop < 2;
    if (end && !state.pressed && !press) { here = {root, state, w, text: '', parts: [], tiles: []}; stale = true; state.unit = null; out(); return false; }
    if (stale) {
      const was = state.text; stale = false; here = {root, state, w, name: w.path ?? '', ...laid(root)}; here.last = Math.max(0, here.text.trimEnd().length - 1); state.text = here.text;
      if (was !== undefined && was !== here.text) {
        const {unit} = state;
        if (unit && was.slice(0, unit.to) !== here.text.slice(0, unit.to)) { state.unit = state.off = null; if (state.pressed && !press) { state.pressed = false; page.pressed(); } }
        if (end && !press) { state.pressed = false; return read(); }
      }
    }
    if (here.text.trim()) return true;
    out(); return false;
  }
  async function look() {
    const mine = ++turn;
    if (pressing || !read()) return;
    follow();
    const {state} = here, now = stand();
    if (!state.unit || state.unit.stood !== now.at) {
      const {off} = state;
      if (off && off.at !== now.at) {
        const by = Math.abs(now.at - off.at), left = now.at > off.at ? [now.all - off.at, now.all - now.at] : [off.at, now.at];
        // At an end none of it is left, so that the first line and the last are reached.
        off.part = Math.max(0, off.part * Math.max(0, left[1]) / Math.max(1, left[0]) - by / Math.max(BACK, Math.abs(off.by) * 1.5)); off.at = now.at;
      }
      const place = now.usual + (off ? off.by * off.part : 0);
      if (state.step > 1) state.step = 1;
      const unit = await piece(at_height(now.up(place)), state.step === 1);
      if (mine !== turn || pressing) return;
      if (!unit) return out();
      const other = state.unit?.from !== unit.from || state.unit.to !== unit.to;
      state.unit = {...unit, stood: now.at}; state.name = '';
      if (other && !chosen()) { draw(); return page.pressed(); }
    }
    if (chosen()) return out();
    draw();
  }

  // --- presses -----------------------------------------------------------------------------------
  /** The place in the text at a point: the letter there, or the one at its height. */
  const place_at = (x, y) => {
    const at = under(x, y); return at < 0 ? at_height(y) : at;
  };
  async function press(x, y, shown) {
    const {state} = here;
    const was = shown && state.unit;
    // What the person selected since the press stays.
    if (!getSelection().isCollapsed || !read(true)) return;
    follow();
    const now = stand(), at = place_at(x, y), top = now.down(y), {zoom, view} = now, left = (x - view.left) / zoom + here.root.scrollLeft;
    const inside = !!was && was === state.unit && seen.some(one => top >= one.top - BESIDE && top <= one.bottom + BESIDE && (state.step < 2 || (left >= one.left - BESIDE && left <= one.right + BESIDE))) && (state.step === 0 || (at >= was.from && at <= was.to));
    const tile = tile_at(at), {text} = here, to = Math.min(tile.to, Math.max(at, tile.from)), from = inside ? Math.max(tile.from, Math.min(was.from, to)) : to, end = inside ? Math.min(tile.to, Math.max(was.to, to)) : to;
    const got = await page.less({before: text.slice(tile.from, from), left: text.slice(from, to), right: text.slice(to, end), after: text.slice(end, tile.to), prose: tile.prose, less: true});
    let step = state.step, unit = got.piece && {from: tile.from + got.piece[0], to: tile.from + got.piece[1]};
    if (inside && unit) { const line = await piece(at, true); step = line && line.from === unit.from && line.to === unit.to ? 1 : 2; } else if (inside) { step = 0; unit = await piece(at, false); } else if (step < 2 || !unit) { step = Math.min(step, 1); unit = await piece(at, step === 1); }
    if (!unit || here?.state !== state || here.text !== text || !getSelection().isCollapsed) return;
    // In a text too short to scroll the light goes on from the press.
    if (now.more) state.more = Math.max(0, Math.min(now.more, now.all * (top - now.first) / Math.max(1, now.end - now.first) - now.top));
    const {at: stood, usual} = stand();
    Object.assign(state, {step, at, unit: {...unit, stood}, name: got.name ?? '', off: {at: stood, by: top - usual, part: 1}, pressed: true});
    draw(); page.pressed();
  }
  let down = null, rolled = -Infinity, presses = Promise.resolve(), finger = null;
  /** What is selected, so that a click tells a drag from what was selected before it. */
  const marked = () => { const one = getSelection(); return one.isCollapsed ? [] : [one.anchorNode, one.anchorOffset, one.focusNode, one.focusOffset]; };
  const starts = (event, {clientX: x, clientY: y}) => { down = here && here.root.contains(event.target) && event.target.closest('.page, .text, .term') && !event.target.closest(TAKES) ? {x, y, time: event.timeStamp, root: here.root, shown: layer.isConnected, was: marked()} : null; };
  const goes = ({root, shown}, x, y) => {
    if (!getSelection().isCollapsed) getSelection().removeAllRanges();
    presses = presses.then(() => {
    if (here?.root !== root) return;
    pressing = true; return Promise.race([press(x, y, shown || layer.isConnected), new Promise(done => setTimeout(done, LATE_MS))]).finally(() => { pressing = false; soon(); });
  }).catch(() => {}); };
  // A finger: iOS makes no click of the second of two quick taps. At the end of a terminal a tap opens the keyboard.
  desk.addEventListener('touchstart', event => { down = null; finger = event.touches.length === 1 ? event.touches[0].clientY : null; if (finger !== null && event.timeStamp - rolled > ROLLS_MS && (layer.isConnected || chosen() || !here?.root.matches('.term'))) starts(event, event.touches[0]); }, {passive: true});
  desk.addEventListener('touchend', event => {
    const it = down, [{clientX: x, clientY: y}] = event.changedTouches; down = null;
    if (!it || !event.cancelable || event.timeStamp - it.time > TAP_MS || Math.hypot(x - it.x, y - it.y) > STILL) return;
    event.preventDefault();
    if (document.activeElement?.matches('input, textarea')) document.activeElement.blur();
    goes(it, x, y);
  });
  desk.addEventListener('pointerdown', event => { if (event.pointerType === 'touch') return; down = null; if (!event.button && !event.shiftKey && !event.ctrlKey && !event.metaKey && !event.altKey) starts(event, event); }, true);
  desk.addEventListener('click', event => {
    const it = down, {clientX: x, clientY: y} = event; if (event.pointerType === 'touch') return; down = null;
    // A drag and a double click select, as the browser has it.
    if (it && event.detail < 2 && Math.hypot(x - it.x, y - it.y) <= STILL && marked().every((one, i) => one === it.was[i])) goes(it, x, y);
  });

  // --- what moves it -----------------------------------------------------------------------------
  const moved = () => { if (here) here.state.pressed = false; soon(); };
  desk.addEventListener('scroll', event => { rolled = event.timeStamp; if (event.target !== here?.root) { if (here?.root.contains(event.target)) soon(); } else if (here.root.scrollTop !== here.state.unit?.stood - here.state.more) moved(); }, {capture: true, passive: true});
  /** Moves the light in a text that is too short to scroll. */
  const pushed = (event, by) => {
    if (!here?.text || !here.root.contains(event.target) || !by) return;
    const {more, most, top} = stand(), {state} = here, was = state.more;
    if (by > 0 ? top >= most - 1 : top <= 0) state.more = Math.max(0, Math.min(more, was + by));
    if (state.more !== was) moved();
  };
  desk.addEventListener('wheel', event => { if (!event.ctrlKey) pushed(event, event.deltaY * (event.deltaMode ? 20 : 1)); }, {passive: true});
  desk.addEventListener('touchmove', event => { if (finger === null || event.touches.length > 1) return; const y = event.touches[0].clientY; pushed(event, finger - y); finger = y; }, {passive: true});
  desk.addEventListener('input', event => { if (here && ended(here.root) && here.root.contains(event.target)) moved(); }, true);
  desk.addEventListener('turn', soon);
  document.addEventListener('selectionchange', soon);
  const heights = new ResizeObserver(() => { stale = true; soon(); });
  new MutationObserver(all => {
    const others = all.filter(({target, addedNodes: [one]}) => target !== layer && one !== layer);
    if (others.some(({target}) => !here || here.root.contains(target))) stale = true;
    if (others.length) soon();
  }).observe(desk, {childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['open']});
  return {
    lit: () => {
      const {unit, name, pressed, at} = here?.state ?? {};
      if (!unit || !layer.isConnected || here.w !== page.front()) return null;
      const {text} = here, end = text.indexOf('\n', unit.to), place = pressed ? Math.max(unit.from + 1, at) : unit.to, words = text.slice(unit.from, unit.to);
      return {range: spans(unit.from, unit.to), place: spans(place - 1, place), words, name, pressed, lines: text.slice(text.lastIndexOf('\n', unit.from - 1) + 1, end < 0 ? text.length : end)};
    },
    rests: () => { if (here) here.state.pressed = false; },
    anew: () => { asked.clear(); rules++; soon(); },
  };
}
