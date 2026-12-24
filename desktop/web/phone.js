// What a phone needs that a computer does not: its keyboard lies over the page, which is not told to be smaller.

/** Where windows have no room beside each other: style.css asks the same. */
export const PHONE = matchMedia('(max-width: 700px), (max-height: 500px) and (pointer: coarse)');

// iOS puts a bar with arrows and a check mark above its keyboard, and no page can take it away. Since iOS 26 the bar floats
// over the page, and what `visualViewport` calls seen goes on behind it: 58 px on an iPhone 17 Pro. Before, the bar was a
// part of the keyboard. That version is told by a CSS feature that came with it, since an installed app does not name it.
export const IOS = /iP(hone|ad|od)/.test(navigator.userAgent);
const BAR = IOS && CSS.supports('animation-timeline: scroll()') ? 60 : 0;
/** Less than this that is not seen is no keyboard. */
const KEYBOARD_LEAST = 120;

/** The row above the keyboard: what a button says, what it is called where that is no word, and the key it plays; one with
 *  no key types itself. */
const KEYS = [['tab', '', 'Tab'], ['ctrl', '', 'Control'], ['↑', 'Line before', 'ArrowUp'], ['↓', 'Next line', 'ArrowDown'], ...[...'|/-~$>"*'].map(one => [one, ''])];
/** What iOS writes for quotes, two hyphens and three dots, and what was typed. */
const PLAIN = {'\u201c': '"', '\u201d': '"', '\u2018': "'", '\u2019': "'", '\u2014': '--', '\u2013': '-', '\u2026': '...'}, FANCY = /[\u2018\u2019\u201c\u201d\u2013\u2014\u2026]/;

function keys(desk) {
  const row = document.createElement('div'), field = () => desk.querySelector('.window.front .live input');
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
      if (input.selectionEnd === input.value.length) input.scrollLeft = input.scrollWidth;
    }});
    if (name) button.ariaLabel = name;
    if (key === 'Control') control = button;
    row.append(button);
  }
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
  if (event.isComposing || event.inputType === 'insertFromPaste' || !FANCY.test(event.data ?? '') || (target.tagName === 'TEXTAREA' && /\.(md|txt)$/.test(target.closest('.window').querySelector('h2').textContent))) return;
  const at = target.selectionStart, from = Math.max(0, at - event.data.length), typed = target.value.slice(from, at);
  target.setRangeText([...typed].map(one => PLAIN[one] ?? one).join(''), from, at, 'end');
}

/** Keeps `desk` where it can be seen while the keyboard is open, with what is typed at its end. */
export function phone(desk) {
  const seen = window.visualViewport;
  if (!seen) return;
  // iOS makes the page larger when a field with small letters is typed in. This stops that, and not the fingers' own zoom.
  if (IOS) { document.querySelector('meta[name=viewport]').content += ', maximum-scale=1'; desk.addEventListener('input', plain, true); }
  keys(desk);
  let last = '100%';
  const fit = () => {
    if (seen.scale > 1.01) return;
    const open = PHONE.matches && document.documentElement.clientHeight - seen.height > KEYBOARD_LEAST, now = open ? seen.height - BAR + 'px' : '100%';
    document.body.classList.toggle('typing', open);
    desk.style.setProperty('--seen-top', open ? seen.offsetTop + 'px' : '0px');
    desk.style.setProperty('--seen', now);
    // iOS moves the page to show the field, and may leave it moved when the keyboard goes.
    if (seen.offsetTop > 0 || scrollY > 0) scrollTo(0, 0);
    // Not at other times: who has scrolled back reads there.
    const terminal = open && now !== last && document.activeElement?.closest('.term');
    if (terminal) terminal.scrollTop = terminal.scrollHeight;
    last = now;
  };
  for (const what of ['resize', 'scroll']) seen.addEventListener(what, fit);
  PHONE.addEventListener('change', fit);
  addEventListener('resize', fit);
  fit();
}
