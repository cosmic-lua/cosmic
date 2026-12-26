// Speech for the agent on a phone: a button in the bar of every window. What is heard stands on a sheet, where the person reads and
// corrects it, and it goes nowhere until they send it. A sheet that is closed in another way than by Cancel keeps it for the next time.
import {Ear} from './hear.js';
import {sheet} from './phone.js';

/** `hear` is that of hear.js, and `say(words)` gives them to the agent. */
export function speaks(desk, {hear, say}) {
  const make = (name, more, ...parts) => { const node = Object.assign(document.createElement(name), more); node.append(...parts); return node; };
  const text = make('textarea', {rows: 1, ariaLabel: 'What you said'}), why = make('p', {className: 'bad', role: 'status'}), who = make('p', {className: 'who'});
  const ear = new Ear(text, hear, said => { why.textContent = said; });
  if (!ear.node) return;
  const send = make('button', {className: 'main', textContent: '✦ Send to the agent'}), off = make('button', {textContent: 'Cancel'});
  const said = sheet('said', make('div', {}, text, why, make('p', {className: 'do'}, off, ear.node, send), who)), open = make('button', {id: 'speak', ariaLabel: 'Speak to the agent'}, ear.node.firstChild.cloneNode(true));
  // Counts what was begun: what is sent late is not the next one.
  let begun = 0;
  const fit = () => { text.style.height = 'auto'; text.style.height = text.scrollHeight + 'px'; send.disabled = !text.value.trim() && ear.state === 'rests'; who.textContent = ear.by + ' writes it down. The agent gets it when you send it.'; };
  text.addEventListener('input', () => { why.textContent = ''; fit(); });
  ear.node.addEventListener('state', fit);
  // The browser takes the microphone only in the press itself.
  open.onclick = () => { begun++; why.textContent = ''; said.showPopover(); if (ear.state === 'rests') ear.begin(); fit(); };
  off.onclick = () => { ear.quits(); text.value = ''; said.hidePopover(); };
  said.addEventListener('beforetoggle', event => { if (event.newState === 'closed') ear.ends(); });
  send.onclick = async () => {
    const mine = begun;
    send.disabled = true;
    const heard = await ear.ends();
    if (mine !== begun) return;
    const words = text.value.replace(/\s+/g, ' ').trim(), there = said.matches(':popover-open');
    fit();
    if (!heard || !there || !words) return;
    text.value = ''; said.hidePopover(); say(words);
  };
  desk.after(open, said);
}
