// The windows as files, for whatever reads and writes files: /dev/windows/N holds
//
//   ctl    read: a line of JSON, as `look` gives for the window (agent.js); write: front, close or place X Y WIDTH HEIGHT, whole
//          lines at a time
//   body   read: the text that the window holds
//
// They have no more rights than the calls of the same names, which do the work.
const encoder = new TextEncoder(), decoder = new TextDecoder(), LOADS_MOST_MS = 3000;
const whole = word => { if (!/^-?\d+$/.test(word)) throw new Error('want place X Y WIDTH HEIGHT, in whole pixels'); return Number(word); };

/** Does what the line `line` says to `window`, by `hand`, the agent that acts for whoever wrote it. */
async function does(hand, window, line) {
  const [word, ...rest] = line.trim().split(/\s+/);
  if (word === 'front' && !rest.length) await hand.act('arrange', {windows: [{window, front: true}]});
  else if (word === 'close' && !rest.length) await hand.act('close', {windows: [window]});
  else if (word === 'place' && rest.length === 4) { const [x, y, width, height] = rest.map(whole); await hand.act('arrange', {windows: [{window, x, y, width, height}]}); }
  else throw new Error(`no such line, "${line.slice(0, 100)}": want front, close or place X Y WIDTH HEIGHT`);
}

async function reads(hand, cosmic, window, name) {
  if (name === 'body') {
    const {text, type, body} = await hand.act('read', {window});
    return text ?? (await cosmic('said', {type, body})).text;
  }
  const row = (await hand.act('look')).windows.find(row => row.window === window);
  if (!row) throw new Error('the window is closed');
  return JSON.stringify(row) + '\n';
}

/** Answers one opening of the file `rest`, as `3/ctl?r`, by `hand`. `cosmic` asks the tab's own program. */
export function windowed(rest, hand, cosmic, to, on) {
  const [, id, name, how] = /^(\d+)\/(ctl|body)\?(r?w?)$/.exec(rest), window = Number(id), fail = error => to({why: error.message});
  let turn = Promise.resolve();
  on(bytes => {
    turn = turn.then(async () => {
      for (const line of decoder.decode(bytes).split('\n')) if (line.trim()) await does(hand, window, line);
      to({done: true});
    }).catch(fail);
  }, () => {});
  if (how === 'rw') return fail(new Error('open it to read or to write, not both'));
  if (how === 'w' && name === 'body') return fail(new Error('the text of a window is only read here'));
  if (how === 'w') return to({opened: true});
  // The program stands still until this ends, and a site may load for long.
  const late = setTimeout(() => fail(new Error('the window still loads')), LOADS_MOST_MS);
  reads(hand, cosmic, window, name).then(said => { to({opened: true}); to({bytes: encoder.encode(said)}); to({end: true}); }, fail).finally(() => clearTimeout(late));
}
