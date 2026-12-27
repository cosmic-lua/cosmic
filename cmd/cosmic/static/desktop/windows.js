// The windows as files, for whatever reads and writes files: /dev/windows/ID, with its id, as k7f2, holds
//
//   ctl    read: a line of JSON, by `row` in agent.js; write: front, save, stop, close, label NAME, or
//          place X Y WIDTH HEIGHT, in pixels or in percent of the desktop, as 50%, but 280 by 160 pixels at least; whole lines at a time
//   body   read: the text that the window holds; write: another text for an editor, as it comes, or a drawn page, once it is
//          closed. An editor keeps it in its file by `save`.
//   bar    read and write: a line of text in the bar of the window, beside its title; the last line that was written stands there, and an empty one takes it out
//   settings  read: a line for each setting of the window, with its name, its value and what it may be; write: such lines, each of
//          which sets one (cosmic/settings.tl). None of one write is set where one of its lines is wrong.
//
// and one with a talk in it, a chat or a terminal whose prompt had words for the agent, has three more:
//
//   session  read: a line of JSON for each message of the talk, then each as it comes (session.js); that of a closed chat ends
//   in     write: a message to the agent there, sent once it is closed. It says that a line in a terminal wrote it, or which program: a script may hold words of an agent's.
//   draft  read: the notes of the person's that wait to be sent there. Only they add and send them, as what is sent is their word
//
// A closed window that held something of its own, as a chat, is there as well, with "open":false in its ctl. It is only read;
// `open k7f2` brings it back, and `rm -r /dev/windows/k7f2` removes a window, open or closed, with all that it held.
//
// and /dev/events has a line of JSON for each thing that happens (events.js), as it comes. It has no end, so it is not among them.
//
// /dev/keys takes the keys that a program asks for, a name on each line, until it is closed (keys.js).
//
// /dev/bar is what `bar` is, for the desktop's own bar: each window, by what runs in it, has a text of its own there until it closes, and so has a program with no
// window until it ends. Read, it gives them all.
//
// /dev/clipboard is the clipboard of the person's computer (clipboard.js).
//
// They have no more rights than an agent's calls (agent.js), which does the work.
import {HTML_MOST} from './agent.js';
import {copies, pastes} from './clipboard.js';
import {KINDS} from './events.js';
const encoder = new TextEncoder(), decoder = new TextDecoder(), LOADS_MOST_MS = 3000, SAID_MOST = 65536;
/** The pixels that `word` stands for on a side of `room` pixels: a whole number of them, or a part of the side, as `50%`. */
function pixels(word, room) {
  if (!/^(-?\d+|\d+(\.\d+)?%)$/.test(word)) throw new Error(`"${word.slice(0, 40)}" is no size: want place X Y WIDTH HEIGHT, each in whole pixels or as 50%`);
  return word.endsWith('%') ? Math.round(parseFloat(word) * room / 100) : Number(word);
}

/** Does what the line `line` says to `window`, by `hand`, the agent that acts for whoever wrote it. */
async function does(hand, window, line) {
  const [word, ...rest] = line.trim().split(/\s+/);
  if (word === 'front' && !rest.length) await hand.does('front', {window});
  else if (word === 'save' && !rest.length) await hand.does('save', {window});
  else if (word === 'stop' && !rest.length) await hand.does('stops', {window});
  else if (word === 'close' && !rest.length) await hand.does('close', {window});
  else if (word === 'label') await hand.does('label', {window, label: rest.join(' ')});
  else if (word === 'place' && rest.length === 4) { const room = hand.desk.size(), [x, y, width, height] = rest.map((word, i) => pixels(word, i % 2 ? room.height : room.width)); await hand.does('place', {window, x, y, width, height}); }
  else throw new Error(`no such line, "${line.slice(0, 100)}": want front, save, stop, close, label NAME or place X Y WIDTH HEIGHT`);
}

async function reads(hand, cosmic, window, name) {
  if (name === 'settings' || name === 'draft') return hand.does(name, {window});
  if (name === 'bar') { const {bar} = hand.window(window); return bar && bar + '\n'; }
  if (name === 'selection') { const {selected} = hand.window(window); return selected ? selected.replace(/\n?$/, '\n') : ''; }
  if (name === 'body') {
    const {text, type, body} = await hand.does('read', {window});
    return text ?? (await cosmic('said', {type, body})).text;
  }
  const row = hand.rows().find(row => row.window === window), shut = hand.desk.closed.get(window);
  if (row) return JSON.stringify({...row, open: true}) + '\n';
  if (!shut) throw new Error('the window is closed');
  const {kind, title, label, closed} = shut;
  return JSON.stringify({window, kind, title, ...(label ? {label} : {}), closed, open: false}) + '\n';
}

/** What is still being done to each window: whoever opens one of its files next finds it done. */
const doing = new Map();
function after(window, work) {
  const last = (doing.get(window) ?? Promise.resolve()).then(work), over = last.catch(() => {});
  doing.set(window, over);
  over.then(() => { if (doing.get(window) === over) doing.delete(window); });
  return last;
}

/** Takes what is written to the body of `window`, of the kind `kind`: `write(bytes)`, and `close()` at its end. */
function takes(hand, window, kind) {
  const page = kind === 'drawing', words = new TextDecoder('utf-8', {ignoreBOM: true});
  let text = '', wrote = false;
  const put = part => { const more = wrote; wrote = true; return hand.does('write', {window, text: part, more}); };
  return {
    async write(bytes) { const part = words.decode(bytes, {stream: true}); if (!page) { if (part) await put(part); } else if ((text += part).length > HTML_MOST) throw new Error('a drawing holds 4 MB at most'); },
    // A page is drawn whole. An editor into which nothing went is empty now, as a file is.
    async close() { if (page) await put(text + words.decode()); else { const rest = words.decode(); if (rest || !wrote) await put(rest); } },
  };
}

/** Takes what is said to the agent of `window`: all that is written is one message. */
function hears(hand, window, to, on, say) {
  const words = new TextDecoder(); let text = '';
  on(bytes => { text += words.decode(bytes, {stream: true}); to(text.length > SAID_MOST ? {why: 'a message has 65536 characters at most'} : {done: true}); },
    () => { text += words.decode(); if (text.trim() && text.length <= SAID_MOST) after(window, () => hand.does('tell', {window, say: text.replace(/\n$/, '')})).catch(error => say(`/dev/windows/${window}/in: ${error.message}\n`)); });
  Promise.resolve().then(() => { hand.talk_in(window); to({opened: true}); }).catch(error => to({why: error.message}));
}

/** Tells what happens until the file is closed: `agent`, of all that no opening of its told yet, and a program of the person's, from now on. */
async function tells(events, agent, to, on) {
  const over = new AbortController(), seen = agent?.heard ?? new Map(KINDS.map(kind => [kind, events.count]));
  on(() => {}, () => over.abort());
  to({opened: true});
  while (!over.signal.aborted) for (const {n, ...one} of await events.next(KINDS, seen, 3_600_000, over.signal)) to({bytes: encoder.encode(JSON.stringify(one) + '\n')});
}

/** Has `puts` show the last line that is written, also one that is not whole yet, and "" where nothing is. */
function bars(puts, to, on) {
  const words = new TextDecoder(); let left = '', wrote = false;
  const put = text => { try { puts(text); to({done: true}); } catch (error) { to({why: error.message}); } };
  on(bytes => { wrote = true; const lines = (left + words.decode(bytes, {stream: true})).split('\n'); left = lines.pop(); put(left || (lines.at(-1) ?? '')); }, () => { if (!wrote) put(''); });
  to({opened: true});
}

/** Has `asked` (keys.js) hold the keys that are written, until the file is closed. */
function asks_keys(asked, to, on) {
  on(bytes => { try { asked.add(decoder.decode(bytes)); to({done: true}); } catch (error) { to({why: error.message}); } }, () => asked.over());
  to({opened: true});
}

/** Answers one opening of the file `rest`, as `k7f2/ctl?r`, by `hand`. `cosmic` asks the tab's own program, and `say` prints what
 *  failed once the file is closed. `agent` is the one whose program it is, if any. */
export function windowed(rest, hand, cosmic, to, on, say, agent) {
  if (rest === 'events?r') return tells(hand.desk.events, agent, to, on);
  if (rest === 'keys?w') return asks_keys(hand.desk.keys(), to, on);
  if (rest === 'bar?w') return bars(text => hand.desk.bars(hand, text), to, on);
  if (rest === 'bar?r') { on(() => {}, () => {}); to({opened: true}); to({bytes: encoder.encode(hand.desk.bar())}); return to({end: true}); }
  if (rest.startsWith('bar')) return to({why: 'open it to read or to write, not both'});
  if (rest === 'clipboard?r') return pastes(hand, to, on);
  if (rest === 'clipboard?w') return copies(hand, to, on, say);
  if (rest.startsWith('clipboard')) return to({why: 'open the clipboard to read or to write, not both'});
  if (rest.startsWith('keys')) return to({why: 'keys are only written, and /dev/events tells of a press'});
  if (rest.startsWith('events')) return to({why: 'events are only read'});
  const fail = error => to({why: error.message}), [, gone] = /^(\w+)\?x$/.exec(rest) ?? [];
  if (gone) { on(() => {}, () => {}); return void after(gone, () => hand.does('remove', {window: gone})).then(() => to({opened: true}), fail); }
  const [, window, name, how] = /^(\w+)\/(ctl|body|bar|settings|session|in|draft|selection)\?(r?w?)$/.exec(rest);
  if (how === 'rw') return fail(new Error('open it to read or to write, not both'));
  if (name === (how === 'r' ? 'in' : 'session')) return fail(new Error(`it is only ${how === 'r' ? 'written' : 'read'}`));
  if (name === 'draft' && how !== 'r') return fail(new Error('it is only read: the person adds notes by Comment, or by LINE | comment'));
  if (name === 'selection' && how !== 'r') return fail(new Error('it is only read: the person selects'));
  if (name === 'session') return void after(window, () => {}).then(async () => {
    const gives = line => to({bytes: encoder.encode(line)});
    let stop = () => {}; on(() => {}, () => stop());
    to({opened: true}); stop = await hand.does('session', {window, gives, over: () => to({end: true})});
  }).catch(fail);
  if (how === 'r') {
    on(() => {}, () => {});
    // The program stands still until this ends, and a site may load for long.
    const late = setTimeout(() => fail(new Error('the window still loads')), LOADS_MOST_MS);
    return void after(window, () => {}).then(() => reads(hand, cosmic, window, name)).then(said => { to({opened: true}); to({bytes: encoder.encode(said)}); to({end: true}); }, fail).finally(() => clearTimeout(late));
  }
  if (name === 'bar') return bars(text => hand.window(window).bars(text), to, on);
  if (name === 'in') return hears(hand, window, to, on, say);
  const kind = hand.desk.windows().find(w => w.id === window)?.kind();
  let body, failed = false;
  on(bytes => {
    after(window, async () => {
      if (body) await body.write(bytes); else if (name === 'settings') await hand.does('settings', {window, text: decoder.decode(bytes)}); else for (const line of decoder.decode(bytes).split('\n')) if (line.trim()) await does(hand, window, line);
      to({done: true});
    }).catch(error => { failed = true; fail(error); });
  }, () => { if (body && !failed) after(window, () => body.close()).catch(error => say(`/dev/windows/${window}/body: ${error.message}\n`)); });
  Promise.resolve().then(() => {
    if (!kind) hand.window(window);
    if (name === 'body') { if (!/^(editor|drawing)$/.test(kind)) throw new Error(`the text of a ${kind} is only read here`); body = takes(hand, window, kind); }
    to({opened: true});
  }).catch(fail);
}
