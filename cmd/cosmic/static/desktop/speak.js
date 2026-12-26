// Speech for the agent on a phone: a button in the bar of every window. What is heard stands on a sheet, where the person reads and
// corrects it, and it goes nowhere until they send it. What is selected, or lit, as the button is pressed goes with it, and stands above it. A sheet that is closed in another way than by Cancel keeps it for the next time.
import {made as make} from './dom.js';
import {Ear} from './hear.js';
import {sheet} from './phone.js';

/** `hear` is that of hear.js, `chosen()` gives what is selected or lit, as comment.js has it, or null, `gets(about)` says who gets words about it, `{w, name}`, and `say(words, about)` gives them to the agent. */
export function speaks(desk, {hear, chosen, gets, say}) {
  const text = make('textarea', {rows: 1, ariaLabel: 'What you said'}), why = make('p', {className: 'bad', role: 'status'}), who = make('p', {className: 'who'});
  const ear = new Ear(text, hear, said => { why.textContent = said; });
  if (!ear.node) return;
  const what = make('span'), none = make('button', {textContent: '×', ariaLabel: 'Leave the selected text out'}), over = make('p', {className: 'about', hidden: true}, what, none);
  const send = make('button', {className: 'main', textContent: '✦ Send to the agent'}), off = make('button', {textContent: 'Cancel'});
  const said = sheet('said', make('div', {}, over, text, why, make('p', {className: 'do'}, off, ear.node, send), who)), open = make('button', {id: 'speak', ariaLabel: 'Speak to the agent'}, ear.node.firstChild.cloneNode(true));
  // Counts what was begun: what is sent late is not the next one.
  let begun = 0, about = null, seen = null, to = null;
  const tells = got => { about = got; over.hidden = !got; what.textContent = got ? got.words.replace(/\s+/g, ' ').trim().slice(0, 200) : ''; over.title = got?.from ?? ''; if (got) to = gets(got); fit(); };
  none.onclick = () => tells(null);
  const fit = () => { text.style.height = 'auto'; text.style.height = text.scrollHeight + 'px'; send.disabled = !text.value.trim() && ear.state === 'rests'; who.textContent = ear.by + ' writes it down. ' + (about ? `${to.name} gets it when you send it.` : 'The agent gets it when you send it.'); };
  text.addEventListener('input', () => { why.textContent = ''; fit(); });
  ear.node.addEventListener('state', fit);
  // The press may drop the selection, so it is read first.
  open.onpointerdown = () => { seen = chosen(); };
  // The browser takes the microphone only in the press itself.
  open.onclick = () => {
    // Words that were kept stay with what they were about.
    const mine = ++begun, kept = !!text.value.trim() || ear.state !== 'rests'; tells(kept ? about : null); (seen ?? chosen()).then(got => { if (!kept && mine === begun) tells(got); }).catch(() => {}); seen = null;
    why.textContent = ''; said.showPopover(); if (ear.state === 'rests') ear.begin(); fit();
  };
  off.onclick = () => { begun++; ear.quits(); text.value = ''; tells(null); said.hidePopover(); };
  said.addEventListener('beforetoggle', event => { if (event.newState === 'closed') ear.ends(); });
  send.onclick = async () => {
    const mine = begun;
    send.disabled = true;
    const heard = await ear.ends();
    if (mine !== begun) return;
    const words = text.value.replace(/\s+/g, ' ').trim(), there = said.matches(':popover-open');
    fit();
    if (!heard || !there || !words) return;
    // They go to nobody whose name was not shown.
    const it = about, now = it && gets(it);
    if (it && now.w !== to.w) { to = now; why.textContent = `This goes to ${now.name} now. Press Send again.`; fit(); return; }
    begun++; text.value = ''; tells(null); said.hidePopover(); if (it) getSelection().removeAllRanges(); say(words, it);
  };
  desk.after(open, said);
}
