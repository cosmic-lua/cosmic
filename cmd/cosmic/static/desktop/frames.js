// The windows of the desktop, whatever they show: where a new one goes, which one is in front, and how one is moved and closed.
import {MAC} from './find.js';
import {$} from './dom.js';
import {IOS, PHONE} from './phone.js';
import {said} from './sight.js';

/** A window or the desktop that has the same size for this long rests. */
const RESTS_MS = 200;

/** The windows of a desktop, which tells `events` of them. `opens(w)` hears of each new one and `closes(w)` of one that goes, and `loses(w)` says
 *  whether a text that is not saved would go with it. `turned()` hears that another one is in front, and `dropped(w, event)` that `w` was dragged, with no
 *  event where the drag broke off. */
export function frames({events, opens, closes, loses, turned, dropped}) {
  const windows = new Map();
  /** The windows, the one on top first: of two at one height, the later one, as the browser draws it. */
  function stack() { return [...windows.values()].reverse().sort((a, b) => b.node.style.zIndex - a.node.style.zIndex); }
  /** The window in use. */
  const in_front = () => [...windows.values()].find(w => w.node.classList.contains('front'));
  let height = 1, placed = 0, shutting = false, told;
  /** Tells that `w` stands elsewhere or has another size, where it does once it rests: `by` the "person", a "program" or the "layout". What the layout
   *  makes of a move of the others' meanwhile is still theirs. */
  function placed_by(w, by) {
    if (by !== 'layout' || !w.by) w.by = by;
    clearTimeout(w.rests); w.rests = setTimeout(() => {
      const now = box(w), was = w.stood, by = w.by; w.by = null;
      if (PHONE.matches || !w.node.isConnected) return;
      w.stood = now;
      if (was && Object.keys(now).some(side => now[side] !== was[side])) events.tell('placed', {window: w.id, ...now, by});
    }, RESTS_MS);
  }
  const box = ({node}) => ({x: node.offsetLeft, y: node.offsetTop, width: node.offsetWidth, height: node.offsetHeight});
  // The browser alone knows that a corner of a window is dragged: the press was on the window itself, and on nothing in it.
  let pressed, room, rests;
  addEventListener('pointerdown', event => { pressed = event.target; }, true);
  const sizes = new ResizeObserver(all => {
    const seen = new Set(all.map(({target}) => target)), desk = seen.has($('desk'));
    for (const w of windows.values()) if (seen.has(w.node)) placed_by(w, w.by ?? (!desk && pressed === w.node ? 'person' : 'layout'));
    if (!desk) return;
    clearTimeout(rests); rests = setTimeout(() => {
      const {clientWidth: width, clientHeight: height} = $('desk'), was = room;
      room = {width, height};
      if (was && (was.width !== width || was.height !== height)) events.tell('resized', room);
    }, RESTS_MS);
  });
  sizes.observe($('desk'));
  /** An id for a window, as `k7f2`: chance alone, as a count would begin anew on each copy of the desktop, with no letter that looks like another or
   *  makes a word. None that a window has or had. */
  function fresh_id() {
    const letters = 'bcdfghjkmnpqrstvwxz', all = letters + '23456789';
    for (;;) { const id = [...crypto.getRandomValues(new Uint32Array(4))].map((one, i) => (i ? all : letters)[one % (i ? all : letters).length]).join(''); if (!used.has(id)) { used.add(id); return id; } }
  }
  /** The ids that windows have or had, and those of the windows that were open last: of an app by `app FILE`, of others by their key. Sites and terminals
   *  are counted anew, so they bring theirs. */
  const used = new Set(), expected = new Map();
  /** The windows that nobody has opened yet, whose programs run already. */
  const ahead = new Map();
  function front(w) {
    const was = w.node.classList.contains('front') && stack()[0] === w;
    w.node.style.zIndex = ++height;
    for (const {node} of windows.values()) node.classList.toggle('front', node === w.node);
    // One that comes up and goes behind another in the same moment was not in use.
    queueMicrotask(() => { const w = in_front(); if (!w || told === w.id) return; told = w.id; events.tell('front', {window: w.id, title: w.name ?? w.heading()}); });
    w.node.dispatchEvent(new Event('turn', {bubbles: true})); if (!was) turned();
    // On a phone the others are out of sight, so what is typed goes to this one, or nowhere.
    if (!PHONE.matches || w.node.contains(document.activeElement)) return;
    // Who writes in a sheet or a question goes on there.
    if (document.activeElement?.closest('[popover]')) return;
    if (w.terminal && document.body.classList.contains('typing')) return w.terminal.input.focus();
    if (document.activeElement?.closest('.window')) document.activeElement.blur();
  }
  /** Puts `w`, which came up by itself, behind the window that is in use. */
  function behind(w) {
    const top = stack().find(other => other !== w);
    w.node.style.zIndex = Math.max(0, height - 1); if (top) front(top);
  }
  /** The window `key`, which nobody sees yet. */
  function framed(key) {
    const node = $('window').content.firstElementChild.cloneNode(true), head = node.firstElementChild;
    let says = '';
    const w = {key, node, body: node.lastElementChild, kind: () => key.split(' ')[0].replace(/^edit$/, 'editor'), heading: () => says,
      says: async () => ({text: said(w.body)}), shut: () => head.lastElementChild.click(), title: text => { says = text; head.firstElementChild.textContent = w.label ? `${text} (${w.label})` : text; },
      // What someone called it, by /dev/windows/ID/ctl. No question to the person names it so.
      labels: label => { w.label = label; w.title(says); },
      // What a program wrote in its bar, by /dev/windows/ID/bar.
      bar: '', bars: text => { head.querySelector('.bar').textContent = w.bar = text; }};
    return w;
  }
  /** The window `key`, made where there is none, with the id `id`, `right` at the right edge. It comes to the front, or, `still`, lies on top without the
   *  keyboard. */
  function show(key, title, wide, tall, {right = false, id = expected.get(key), still = false} = {}) {
    let w = windows.get(key);
    if (!w) {
      w = ahead.get(key) ?? framed(key); ahead.delete(key); w.id = id ?? fresh_id(); expected.delete(key);
      const {node} = w, head = node.firstElementChild;
      const desk = $('desk').getBoundingClientRect(), beside = windows.get('guide')?.node.offsetLeft ?? 0, step = placed++ % 7;
      // A new window leaves the guide to be read, where there is room beside it.
      const room = {width: beside > wide + 30 ? beside : desk.width, height: desk.height};
      node.style.width = Math.min(wide, room.width - 20) + 'px'; node.style.height = Math.min(tall, room.height - 20) + 'px';
      node.style.left = Math.max(8, Math.min(20 + (step % 2) * (room.width - wide - 40) + step * 14, room.width - wide - 10)) + 'px'; node.style.top = Math.max(8, Math.min(16 + step * (step % 2 ? 90 : 38), room.height - tall - 10)) + 'px';
      if (key === 'terminal 1' && desk.width > wide + 60) { node.style.left = Math.round((desk.width - wide) / 2) + 'px'; node.style.top = Math.round(Math.max(16, (desk.height - tall) * 0.4)) + 'px'; }
      if (right) { node.style.left = Math.max(8, room.width - wide - 20) + 'px'; node.style.top = '16px'; placed--; }
      node.addEventListener('pointerdown', () => { if (!PHONE.matches) front(w); });
      head.onclick = event => {
        if (event.target.closest('button, select')) return;
        if (!PHONE.matches) w.terminal?.input.focus({preventScroll: true});
      };
      head.lastElementChild.onclick = event => {
        if (loses(w) && !w.sure) { w.sure = true; return w.title(title + ' is not saved. Close it again to drop the change.'); }
        closes(w); sizes.unobserve(node); node.remove(); windows.delete(key); events.tell('closed', {window: w.id, title: w.name ?? w.heading()});
        const next = stack()[0];
        if (!next) return;
        front(next); if ((event.isTrusted || shutting) && !PHONE.matches && !next.agent) next.terminal?.input.focus({preventScroll: true});
      };
      head.ondblclick = event => { if (!event.target.closest('button, select') && !PHONE.matches) { node.classList.toggle('wide'); placed_by(w, 'person'); } };
      head.onpointerdown = event => {
        if (event.target.closest('button, select') || node.classList.contains('wide') || PHONE.matches) return;
        const x = event.clientX - node.offsetLeft, y = event.clientY - node.offsetTop, at = {left: node.offsetLeft, top: node.offsetTop};
        head.setPointerCapture(event.pointerId);
        head.onpointermove = e => { node.style.left = e.clientX - x + 'px'; node.style.top = Math.max(0, e.clientY - y) + 'px'; };
        head.onpointercancel = () => { head.onpointermove = null; placed_by(w, 'person'); dropped(w); };
        head.onpointerup = e => { head.onpointermove = null; if (e.clientX - x !== at.left || e.clientY - y !== at.top) { placed_by(w, 'person'); dropped(w, e); } };
      };
      opens(w); windows.set(key, w); $('desk').append(node); events.tell('opened', {window: w.id, title}); if (!PHONE.matches) w.stood = box(w); sizes.observe(node);
    }
    w.title(title); if (still) w.node.style.zIndex = ++height; else front(w);
    return w;
  }
  /** Marks `w` as opened by `agent`, where there is one. */
  function marked(w, agent) { w.agent = agent ?? null; w.node.classList.toggle('agents', !!agent); return w; }
  /** Marks `w` as `agent`'s, unless the person had it open. */
  const shown = (w, agent) => 'agent' in w ? w : marked(w, agent);
  /** Closes the window in front. */
  function shut() { if (document.querySelector('dialog:modal')) return; shutting = true; try { (in_front() ?? stack()[0])?.node.querySelector('.close')?.click(); } finally { shutting = false; } }
  // A tab of a browser never gets this key. The page in a window of its own does, and in full screen where it may ask.
  addEventListener('keydown', event => {
    if (event.key?.toLowerCase() !== 'w' || event.altKey || !(event.metaKey || (event.ctrlKey && !event.target.closest?.('.term')))) return;
    event.preventDefault(); if (!event.repeat) shut();
  });
  let keeps = null, copied = false;
  /** The letter of a key, also on a keyboard of other letters; and whether the key that this system has for such things is held with it. */
  const letter = ({key, code}) => (/^[a-z]$/i.test(key) ? key : code?.replace(/^Key/, '') ?? '').toLowerCase(), held = event => MAC ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey;
  addEventListener('keydown', event => {
    if (!keeps || /^(Control|Meta|Shift|Alt|CapsLock)$/.test(event.key) || (held(event) && letter(event) === 'a')) return;
    // A copy leaves what is selected. Where Ctrl-C also ends a program, the second one does.
    if (held(event) && (letter(event) === 'c' || event.key === 'Insert') && !copied) { copied = !MAC; return; }
    if (event.target === keeps) keeps.setSelectionRange(0, keeps.value.length);
    keeps = null;
  }, true);
  // Cmd-A, or Ctrl-A, takes the text of the window in front, and not the whole page. A field has it for its own text; the line of a prompt or of a chat, where it is empty or
  // all selected already, gives it to the window.
  addEventListener('keydown', event => {
    if (event.defaultPrevented || letter(event) !== 'a' || event.altKey || event.shiftKey || !held(event)) return;
    const w = in_front(), field = event.target.closest?.('textarea, [contenteditable], input:not([type=checkbox], [type=radio], [type=range], [type=color], [type=file], [type=button])'), {selectionStart: from, selectionEnd: to, value} = field ?? {};
    if (document.querySelector('dialog:modal') || (field && !(field.matches('.window.front :is(.entry, .message textarea)') && from === 0 && to === value.length))) return;
    event.preventDefault();
    if (!w) return;
    const typed = w.body.querySelector('.editor textarea');
    if (typed && !w.body.querySelector('.page, .text')) { typed.focus({preventScroll: true}); typed.select(); return; }
    const all = w.body.querySelector('.term > :first-child, .told') ?? w.body;
    if (!all.textContent) return;
    // iOS shows no selection beside a field that has the focus. Elsewhere the prompt keeps the keys: the next one but a copy goes there.
    if (IOS) field?.blur(); else { keeps = field; copied = false; }
    getSelection().selectAllChildren(all);
  });
  // Whoever selected what a terminal or a chat shows, as to copy it, types and pastes there next: its field takes that. A space scrolls.
  addEventListener('keydown', event => {
    const {key, ctrlKey, metaKey, altKey, target} = event, w = in_front(), field = w?.terminal?.input ?? w?.chat?.text;
    if (!field || !event.isTrusted || event.defaultPrevented || altKey || document.body.classList.contains('pen') || (target !== document.body && !w.node.contains(target)) || target.closest?.('input, textarea, select, button, a, summary, [contenteditable]') || document.querySelector('dialog:modal')) return;
    if (ctrlKey || metaKey ? letter(event) === 'v' : key.length === 1 && key !== ' ') field.focus({preventScroll: true});
  });
  // An app that is in front has the keys that no field takes.
  addEventListener('keydown', event => { if (!event.defaultPrevented && (event.target === document.body || event.target.closest?.('.window.front')) && in_front()?.takes_key?.(event)) event.preventDefault(); });
  document.addEventListener('fullscreenchange', () => { if (document.fullscreenElement) navigator.keyboard?.lock?.(['KeyW']).catch(() => {}); });
  return {windows, stack, in_front, front, placed_by, behind, used, expected, ahead, framed, show, marked, shown};
}
