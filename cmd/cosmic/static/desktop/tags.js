// The tag of each window: its setting `tag`, commands and words for the agent with a `;` between two, which the person edits. It is a row of buttons under the title.
// On a phone it is one line above the bar, and a press there opens it as a list, one piece in each row, as buttons of that size have no room.
import {el, made as make} from './dom.js';
import {PHONE, sheet} from './phone.js';

export const TAG = {name: 'tag', value: ''};
/** A row that changed takes no press for this long: it may have been meant for what stood there before. */
const NEW_MS = 500, STAR = '✦ ';

/** `row(w)` says what the row of `w` is made for, {names, chosen, file}, and `changed(w)` hears of a new one. `for_agent(line)` is whether a piece is words for the agent, or null where nobody can say yet.
 *  `runs(w, line)` runs a command, and `says(w, words, about, to)` gives words of the tag of `w` to `to`, a chat of `gets()`, {to, name}, with `chosen()`, what is selected or lit. */
export function tagging(desk, {cosmic, note, changed, row: made_for, for_agent, chosen, runs, gets, says}) {
  /** What the buttons of `w` do, {line, words}, by the window: `words` where it is for the agent. */
  const pieces = new WeakMap(), whose = new Map(), fails = error => note(error.message);
  const label = ({line, words}) => words ? STAR + line : line;
  /** Reads the tag of `w` again, and shows its row, each piece as a button that says just what it does. */
  async function reads(w) {
    const mine = w.tagging = (w.tagging ?? 0) + 1, {names, chosen: set, file} = made_for(w), {changes} = await cosmic('settings', {list: [TAG], names, chosen: set}), tag = changes[0]?.value ?? '';
    const {commands} = tag ? await cosmic('row', {tag, file}) : {commands: []};
    if (mine !== w.tagging) return;
    w.tag = tag; draws(w, commands);
    // A piece is a command until the shell, which may only start, says that it is words.
    const asked = commands.filter(line => line !== 'Settings' && !line.startsWith(STAR) && !whose.has(line));
    if (!asked.length) return;
    await Promise.all(asked.map(async line => { const said = await for_agent(line); if (said !== null) whose.set(line, said); }));
    if (mine === w.tagging) draws(w, commands);
  }
  function draws(w, commands) {
    const all = commands.map(line => line.startsWith(STAR) ? {line: line.slice(STAR.length).trim(), words: true} : {line, words: whose.get(line) === true}); pieces.set(w, all);
    const row = w.node.querySelector('.tags') ?? el('div', null, {className: 'tags'});
    // What the person types there stays, and so does a row that is the same.
    if (row.querySelector('input') || (all.length && all.map(label).join('\n') === [...row.children].map(one => one.textContent).join('\n'))) return;
    const since = performance.now();
    row.replaceChildren(...all.map(one => {
      let about = null;
      // The press may drop the selection, so it is read first.
      return el('button', label(one), {onpointerdown: () => { about = one.words ? chosen() : null; }, onclick: () => { const met = about; about = null; if (!PHONE.matches && performance.now() - since > NEW_MS) does(w, one, met ?? (one.words ? chosen() : null)).catch(fails); }});
    }));
    row.onpointerdown = () => { if (PHONE.matches) list.meets(); };
    row.onclick = () => { if (PHONE.matches) list.opens(w); };
    if (all.length) w.body.before(row); else row.remove();
  }
  /** Does a piece of the tag of `w`. What is selected in another window is not meant. */
  async function does(w, {line, words}, about, to = gets().to) { if (!words) return runs(w, line); const got = await about; says(w, line, got?.w === w ? got : null, to); }
  /** Has `value` be the tag of `w` alone. */
  const sets = (w, value) => { w.chosen = {...w.chosen, tag: value}; return reads(w).then(() => changed(w)); };
  /** Keeps `text`, which the person typed, where it can be a tag. */
  async function keeps(w, text) {
    const {changes} = await cosmic('settings', {list: [{...TAG, value: w.tag}], text: `tag ${text}`});
    if (changes.length) w.chosen = {...w.chosen, tag: changes[0].value};
  }
  const HINT = w => w.path === undefined ? 'ls; what is this?; Settings' : 'wc -w $file; what is this?; Settings', FIELD = {spellcheck: false, autocapitalize: 'off', autocomplete: 'off', ariaLabel: 'Commands of this window, with ; between them'};
  /** Has the person type the tag of `w` in the place of the row. Enter keeps it, and Escape leaves it as it was. */
  function types(w) {
    const over = () => { row.replaceChildren(); return reads(w); };
    if (w.node.querySelector('.tags input')) return w.node.querySelector('.tags input').focus();
    const row = w.node.querySelector('.tags') ?? el('div', null, {className: 'tags'}), field = el('input', null, {...FIELD, value: w.tag, placeholder: HINT(w)});
    field.onkeydown = async event => {
      if (event.key === 'Escape') { event.stopPropagation(); return void over(); }
      if (event.key !== 'Enter' || event.isComposing) return;
      try { await keeps(w, field.value); await over(); changed(w); } catch (error) { w.title(error.message); }
    };
    row.replaceChildren(field); w.body.before(row); field.focus();
  }
  const list = listing(desk, {pieces, does, fails, chosen, gets, FIELD, HINT, keeps: async (w, text) => { await keeps(w, text); await reads(w); changed(w); }});
  const opens = w => { const button = w.node.querySelector('.tag'); button.onpointerdown = () => { if (PHONE.matches) list.meets(); }; button.onclick = () => { if (PHONE.matches) list.opens(w); else types(w); }; };
  return {opens, reads, sets};
}

/** The list on a phone, which has a row for each piece, and one to change them. It stays as it was drawn, whatever a program makes of the tag meanwhile. */
function listing(desk, {pieces, does, fails, chosen, gets, FIELD, HINT, keeps}) {
  const what = make('span'), none = make('button', {textContent: '×', ariaLabel: 'Leave the selected text out'}), over = make('p', {className: 'about', hidden: true}, what, none);
  const rows = make('div'), who = make('p', {className: 'who'}), text = make('textarea', {...FIELD, rows: 3, enterKeyHint: 'done'}), why = make('p', {className: 'bad', role: 'status'});
  const off = make('button', {textContent: 'Cancel', onclick: () => node.hidePopover()}), keep = make('button', {className: 'main', textContent: 'Keep'}), form = make('div', {hidden: true}, text, why, make('p', {className: 'do'}, off, keep));
  const node = sheet('tags', make('div', {}, over, rows, who, form));
  // Counts the openings: what is found late is not for the next one.
  let w = null, about = null, seen = null, begun = 0, since = 0;
  const tells = got => { about = got; over.hidden = !got; what.textContent = got ? got.words.replace(/\s+/g, ' ').trim().slice(0, 200) : ''; };
  const changes = () => { tells(null); rows.hidden = who.hidden = true; form.hidden = false; text.value = w.tag; text.placeholder = HINT(w); why.textContent = ''; text.focus(); };
  const keeping = async () => { const mine = begun; try { await keeps(w, text.value.replace(/\s*\n\s*/g, ' ')); if (mine === begun) node.hidePopover(); } catch (error) { why.textContent = error.message; } };
  none.onclick = () => { begun++; tells(null); };
  keep.onclick = keeping;
  text.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); keeping(); } };
  desk.after(node);
  return {
    /** A press on what opens the list has begun, which may drop the selection. */
    meets: () => { seen = chosen(); },
    opens(of) {
      const mine = ++begun, all = pieces.get(of) ?? [], to_agent = all.some(({words}) => words), met = seen ?? chosen(), {to, name} = gets();
      w = of; seen = null; tells(null);
      rows.hidden = false; form.hidden = true; who.hidden = !to_agent; who.textContent = to_agent ? `${name} gets what you send.` : '';
      rows.replaceChildren(...all.map(one => make('p', {}, make('button', {className: 'to', onclick: () => { if (performance.now() - since < NEW_MS) return; begun++; node.hidePopover(); does(of, one, about, to).catch(fails); }}, make('span', {}, one.line), make('small', {}, one.words ? 'Send' : one.line === 'Settings' ? 'Open' : 'Run')))),
        make('p', {className: 'new'}, make('button', {textContent: 'Change these', onclick: changes})));
      // The second tap of a double tap on the line is for no row.
      since = performance.now(); node.showPopover();
      if (!all.length) return changes();
      if (to_agent) met.then(got => { if (mine === begun && got?.w === of) tells(got); }).catch(() => {});
    },
  };
}
