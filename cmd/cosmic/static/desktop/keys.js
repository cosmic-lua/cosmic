// The keys that programs ask for: /dev/keys takes a name on each line, as alt+h, and they are the program's until it closes the file. A press is then
// told as the event `key` (events.js), and nothing else on the desktop hears it. What the person types without Alt, Ctrl or Cmd is never told.

const HOLDS = ['ctrl', 'alt', 'shift', 'meta'], NAMES = {ArrowLeft: 'left', ArrowRight: 'right', ArrowUp: 'up', ArrowDown: 'down', Enter: 'enter', Space: 'space', Tab: 'tab', Backspace: 'backspace',
  Minus: 'minus', Equal: 'equal', BracketLeft: '[', BracketRight: ']', Semicolon: ';', Quote: "'", Backquote: '`', Backslash: '\\', Comma: ',', Period: '.', Slash: '/'};
const KNOWN = new Set([...'abcdefghijklmnopqrstuvwxyz0123456789', ...Object.values(NAMES), ...Array.from({length: 12}, (_, i) => `f${i + 1}`)]);

/** `line` as `pressed` names the key: what is held in one order. */
export function key_name(line) {
  const parts = line.trim().toLowerCase().split('+'), key = parts.pop(), held = HOLDS.filter(one => parts.includes(one)), said = line.slice(0, 40);
  if (!KNOWN.has(key) || held.length !== parts.length) throw new Error(`"${said}" is no key: want one such as alt+h, ctrl+shift+left or f5, of ctrl, alt, shift and meta, which is Cmd`);
  if (!/^f\d/.test(key) && !held.some(one => one !== 'shift')) throw new Error(`"${said}" is a key that types: hold ctrl, alt or meta with it`);
  return [...held, key].join('+');
}
/** The name of the key of `event`: by its letter, or, where Alt or Shift makes another sign of it, by its place on the keyboard. */
export function pressed({key, code, ctrlKey, altKey, shiftKey, metaKey}) {
  const name = /^[a-z0-9]$/i.test(key) ? key.toLowerCase() : /^F\d+$/.test(code) ? code.toLowerCase() : NAMES[code] ?? /^(?:Key|Digit)(\w)$/.exec(code)?.[1].toLowerCase();
  return name && [...HOLDS.filter((_, i) => [ctrlKey, altKey, shiftKey, metaKey][i]), name].join('+');
}

/** The keys that are asked for. `tell(name)` hears of a press, but not while `busy()`, when the page itself asks something. */
export function keys({tell, busy}) {
  const asked = new Set();
  addEventListener('keydown', event => {
    // AltGr types letters, and looks like Ctrl and Alt.
    if (!event.isTrusted || !asked.size || event.isComposing || event.getModifierState('AltGraph') || busy()) return;
    const name = pressed(event);
    if (![...asked].some(names => names.has(name))) return;
    event.preventDefault(); event.stopImmediatePropagation(); tell(name);
  }, true);
  /** Another program that asks: `add(lines)` takes more keys, all of them or none, and `over()` gives them back. */
  return () => { const names = new Set(); asked.add(names); return {add: lines => { for (const name of lines.split('\n').filter(line => line.trim()).map(key_name)) names.add(name); }, over: () => asked.delete(names)}; };
}
