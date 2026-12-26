// What a phone needs that a computer does not: its keyboard lies over the page, which is not told to be smaller.
import {covered} from './look.js';

/** Where windows have no room beside each other: style.css asks the same. */
export const PHONE = matchMedia('(max-width: 700px), (max-height: 500px) and (pointer: coarse)');

export const IOS = /iP(hone|ad|od)/.test(navigator.userAgent);
/** Less than this that is not seen is no keyboard. */
const KEYBOARD_LEAST = 120;

/** The row above the keyboard: what a button says, what it is called where that is no word, and the key it plays; one with
 *  no key types itself. */
const KEYS = [['tab', '', 'Tab'], ['ctrl', '', 'Control'], ['↑', 'Line before', 'ArrowUp'], ['↓', 'Next line', 'ArrowDown'], ...[...'|/-~$>"*'].map(one => [one, ''])];
/** The same for a program or a table in an editor: what a phone's keyboard has on its second page and its third. */
const SIGNS = [...'"=(){}[]_,.:<>-#'];
/** What iOS writes for quotes, two hyphens and three dots, and what was typed. */
const PLAIN = {'\u201c': '"', '\u201d': '"', '\u2018': "'", '\u2019': "'", '\u2014': '--', '\u2013': '-', '\u2026': '...'}, FANCY = /[\u2018\u2019\u201c\u201d\u2013\u2014\u2026]/;

function keys(desk) {
  const row = document.createElement('div'), field = () => desk.querySelector('.window.front .live .entry');
  let control = null;
  const press = on => control.setAttribute('aria-pressed', on);
  const play = (key, ctrlKey) => field()?.dispatchEvent(new KeyboardEvent('keydown', {key, ctrlKey, bubbles: true, cancelable: true}));
  row.id = 'keys';
  for (const [text, name, key] of KEYS) {
    const button = Object.assign(document.createElement('button'), {textContent: text, onclick: () => {
      const input = field();
      if (!input) return;
      if (key === 'Control') return press(control.getAttribute('aria-pressed') !== 'true');
      press(false);
      if (key) return void play(key, false);
      input.setRangeText(text, input.selectionStart, input.selectionEnd, 'end');
      // The page is told of it as of a key.
      input.dispatchEvent(new Event('input', {bubbles: true}));
      if (input.selectionEnd === input.value.length) input.scrollLeft = input.scrollWidth;
    }});
    if (name) button.ariaLabel = name;
    if (key === 'Control') control = button;
    row.append(button);
  }
  for (const sign of SIGNS) row.append(Object.assign(document.createElement('button'), {textContent: sign, className: 'sign', onclick: () => {
    // The one way to write in a field that the field can undo.
    if (document.activeElement?.closest('.editor')) document.execCommand('insertText', false, sign);
  }}));
  press(false);
  // The field keeps the keyboard.
  row.addEventListener('mousedown', event => event.preventDefault());
  desk.append(row);
  // Enter gives no `beforeinput`, and a Ctrl left from the line before would end the shell with the next `d`.
  desk.addEventListener('keydown', event => { if (event.isTrusted && event.key === 'Enter') press(false); }, true);
  desk.addEventListener('beforeinput', event => {
    if (control.getAttribute('aria-pressed') !== 'true' || event.target !== field()) return;
    press(false);
    if (event.data?.length === 1) { event.preventDefault(); play(event.data.toLowerCase(), true); }
  });
}

/** Undoes what iOS makes of quotes and hyphens while they are typed: a shell and a program need them plain, prose does not. */
function plain(event) {
  const {target} = event;
  if (event.isComposing || event.inputType === 'insertFromPaste' || !FANCY.test(event.data ?? '') || /\.(md|txt)$/i.test(target.dataset.path ?? '')) return;
  const at = target.selectionStart, from = Math.max(0, at - event.data.length), typed = target.value.slice(from, at);
  target.setRangeText([...typed].map(one => PLAIN[one] ?? one).join(''), from, at, 'end');
}

const make = (name, more, ...parts) => { const node = Object.assign(document.createElement(name), more); node.append(...parts); return node; };
/** What comes from below over the whole page, with `inside` at its end: a tap beside that closes it, and reaches nothing else. No style of
 *  the person's or an agent's is laid over it (look.js), so what it says and sends is what is seen. */
export function sheet(id, inside) {
  let beside = false;
  const node = make('div', {id, className: 'sheet', popover: 'auto', onpointerdown: event => { beside = event.target === node; }, onclick: event => { if (beside && event.target === node) node.hidePopover(); }}, inside);
  node.addEventListener('beforetoggle', event => covered(id, event.newState === 'open'));
  return node;
}
/** A swipe goes at least this far, in pixels. */
const SWIPE_LEAST = 50;
/** The button of all windows and their list, and the swipe along the bar. `all()` is the windows in the order they were opened, `front(w)` shows one,
 *  `opens` has a function for each kind that the list offers. */
function switches(desk, {all, front, opens}) {
  const rows = make('div'), list = sheet('windows', rows), button = make('button', {id: 'all', ariaLabel: 'All windows', popoverTargetElement: list});
  const draw = () => rows.replaceChildren(...all().map(w => {
    const {classList} = w.node, says = [classList.contains('agents') && 'Agent', classList.contains('apps') && 'App', {asks: 'asks you', working: 'at work'}[w.state]].filter(Boolean).join(', ');
    const to = make('button', {className: 'to', onclick: () => goes(w)}, make('span', {}, w.label ? `${w.heading()} (${w.label})` : w.heading(), ...(w.warned ? [make('small', {}, w.warned)] : [])), make('small', {}, says)), row = make('p', {className: classList.contains('front') ? 'now' : ''}, to);
    // One that is not saved stays, and says so here too.
    if (!w.main) row.append(make('button', {className: 'off', ariaLabel: `Close ${w.heading()}`, textContent: '×', onclick: () => { if (all().includes(w)) w.shut(); draw(); }}));
    return row;
  }), make('p', {className: 'new'}, ...Object.entries(opens).map(([name, open]) => make('button', {textContent: name, onclick: () => { list.hidePopover(); open(); }}))));
  list.addEventListener('beforetoggle', event => { if (event.newState === 'open') draw(); });
  // One may have closed since the list was drawn.
  const goes = w => { if (!all().includes(w)) return draw(); list.hidePopover(); front(w); };
  let from = null;
  const bar = event => PHONE.matches && event.target.closest('.window > header');
  desk.addEventListener('pointerdown', event => { from = bar(event) ? event.clientX : null; });
  desk.addEventListener('pointerup', event => {
    const far = from === null ? 0 : event.clientX - from, there = all(), at = there.findIndex(w => w.node.classList.contains('front'));
    from = null;
    if (Math.abs(far) >= SWIPE_LEAST && there.length > 1) front(there.at((at + (far < 0 ? 1 : -1)) % there.length));
  });
  desk.addEventListener('click', event => { if (bar(event) && !event.target.closest('button')) list.showPopover(); });
  desk.after(button, list);
}

/** Keeps `desk` where it can be seen while the keyboard is open, with what is typed at its end. What `visualViewport`
 *  calls seen ends above the bar with arrows that iOS puts over its keyboard. */
export function phone(desk, windows) {
  switches(desk, windows);
  const seen = window.visualViewport;
  if (!seen) return;
  // iOS makes the page larger when a field with small letters is typed in. This stops that, and not the fingers' own zoom.
  if (IOS) { document.querySelector('meta[name=viewport]').content += ', maximum-scale=1'; desk.addEventListener('input', plain, true); }
  keys(desk);
  // While a field has the focus, iOS brings the keyboard back over a word that is chosen by a long press beside it, and shows neither the choice nor its menu.
  document.addEventListener('selectionchange', () => {
    const chosen = getSelection(), field = document.activeElement?.closest('.live'), at = chosen.anchorNode?.parentElement;
    if (PHONE.matches && field && !chosen.isCollapsed && at?.closest('.term') && !at.closest('.live')) document.activeElement.blur();
  });
  let last = '100%', back;
  const fit = () => {
    clearTimeout(back);
    if (seen.scale > 1.01) return;
    const open = PHONE.matches && document.documentElement.clientHeight - seen.height > KEYBOARD_LEAST, now = open ? seen.height + 'px' : '100%';
    document.body.classList.toggle('typing', open);
    document.body.style.setProperty('--seen-top', open ? seen.offsetTop + 'px' : '0px');
    document.body.style.setProperty('--seen', now);
    // iOS moves the page to show the field, and may leave it moved when the keyboard goes.
    // Else a finger may move it: to go back at each step of that would make the page shake, so that waits until it moves no more.
    if (seen.offsetTop > 0 || scrollY > 0) if (now !== last) scrollTo(0, 0); else back = setTimeout(() => scrollTo(0, 0), 250);
    // Not at other times: who has scrolled back reads there.
    const terminal = open && now !== last && document.activeElement?.closest('.term');
    if (terminal) terminal.scrollTop = terminal.scrollHeight;
    const page = open && now !== last && document.activeElement?.closest('.editor');
    if (page) requestAnimationFrame(() => page.dispatchEvent(new Event('fit')));
    last = now;
  };
  for (const what of ['resize', 'scroll']) seen.addEventListener(what, fit);
  PHONE.addEventListener('change', fit);
  addEventListener('resize', fit);
  fit();
}
