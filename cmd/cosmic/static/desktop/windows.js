// The windows as files, for whatever reads and writes files: /dev/windows/N holds
//
//   ctl    read: a line of JSON, as `look` gives for the window (agent.js); write, a line each: front, close, place X Y WIDTH HEIGHT
//   body   read: the text that the window holds
//
// They have no more rights than the calls of the same names, which do the work.
const encoder = new TextEncoder(), whole = word => { if (!/^-?\d+$/.test(word ?? '')) throw new Error('want place X Y WIDTH HEIGHT, in whole pixels'); return Number(word); };

/** Does what the line `line` says to `window`, by `hand`, the agent that acts for whoever wrote it. */
async function does(hand, window, line) {
  const [word, ...rest] = line.trim().split(/\s+/);
  if (word === 'front' && !rest.length) await hand.act('arrange', {windows: [{window, front: true}]});
  else if (word === 'close' && !rest.length) await hand.act('close', {windows: [window]});
  else if (word === 'place' && rest.length === 4) { const [x, y, width, height] = rest.map(whole); await hand.act('arrange', {windows: [{window, x, y, width, height}]}); }
  else throw new Error(`no such line, "${line.slice(0, 100)}": want front, close or place X Y WIDTH HEIGHT`);
}

async function reads(hand, window, name) {
  if (name === 'body') return (await hand.act('read', {window})).text ?? '';
  const row = (await hand.act('look')).windows.find(row => row.window === window);
  if (!row) throw new Error('the window is closed');
  return JSON.stringify(row) + '\n';
}

/** Answers one opening of the file `rest`, as `3/ctl?rw`, by `hand`. */
export function windowed(rest, hand, to, on) {
  const [, id, name, how] = /^(\d+)\/(ctl|body)\?(r?w?)$/.exec(rest), window = Number(id), text = new TextDecoder(), fail = error => to({why: error.message});
  let turn = Promise.resolve();
  on(bytes => {
    turn = turn.then(async () => {
      for (const line of text.decode(bytes).split('\n')) if (line.trim()) await does(hand, window, line);
      to({done: true});
    }).catch(fail);
  }, () => {});
  if (how.includes('w') && name === 'body') return fail(new Error('a window\'s text is only read here'));
  to({opened: true});
  if (how.includes('r')) reads(hand, window, name).then(said => { to({bytes: encoder.encode(said)}); to({end: true}); }, fail);
}
