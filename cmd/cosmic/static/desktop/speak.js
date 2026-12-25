// Speech for the agent on a phone: a button in the bar of every window. What is heard stands on a sheet, where the person reads and
// corrects it, and it goes nowhere until they send it.
import {Ear} from './hear.js';

/** `hear` is that of hear.js, and `say(words)` gives them to the agent. */
export function speaks(desk, {hear, say}) {
  const make = (name, more, ...parts) => { const node = Object.assign(document.createElement(name), more); node.append(...parts); return node; };
  const text = make('textarea', {rows: 1, ariaLabel: 'What you said'}), why = make('p', {className: 'bad', role: 'status'});
  const ear = new Ear(text, hear, said => { why.textContent = said; });
  if (!ear.node) return;
  const send = make('button', {className: 'main', textContent: '✦ Send to the agent'}), off = make('button', {textContent: 'Cancel'});
  const sheet = make('div', {id: 'said', popover: 'auto'}, text, why, make('div', {}, off, ear.node, send)), open = make('button', {id: 'speak', ariaLabel: 'Speak to the agent'}, ear.node.firstChild.cloneNode(true));
  const fit = () => { text.style.height = 'auto'; text.style.height = text.scrollHeight + 'px'; send.disabled = !text.value.trim() && ear.state === 'rests'; };
  text.addEventListener('input', () => { why.textContent = ''; fit(); });
  // The browser takes the microphone only in the press itself.
  open.onclick = () => { text.value = why.textContent = ''; sheet.showPopover(); ear.begin(); fit(); };
  off.onclick = () => sheet.hidePopover();
  sheet.addEventListener('beforetoggle', event => { if (event.newState === 'closed') ear.quits(); });
  send.onclick = async () => {
    send.disabled = true;
    await ear.ends();
    const words = text.value.replace(/\s+/g, ' ').trim(), there = sheet.matches(':popover-open');
    fit();
    if (!there || !words) return;
    sheet.hidePopover(); say(words);
  };
  desk.after(open, sheet);
}
