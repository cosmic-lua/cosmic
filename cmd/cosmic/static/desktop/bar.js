// The desktop's own bar, along its upper edge: a text of each program that wrote one to /dev/bar (windows.js). It is there only while it holds a text.
import {$, el} from './dom.js';

const texts = new Map();
function draws() {
  $('bar').replaceChildren(...[...texts.values()].map(text => el('span', text)));
  document.documentElement.classList.toggle('texted', texts.size > 0);
}
/** Puts `text` in the bar for `owner`, a window's id or whatever else stands for a program, in the place of what it had there. "" takes it out. */
export function puts(owner, text) { if (text) texts.set(owner, text); else texts.delete(owner); draws(); }
export const has = owner => texts.has(owner);
/** The texts that are there, a line for each. */
export const reads = () => [...texts.values()].map(text => text + '\n').join('');
