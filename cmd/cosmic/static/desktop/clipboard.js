// The clipboard of the person's computer as the file /dev/clipboard. What is written there is copied once the file is closed, and what is read is
// what they copied last, here or in another program. Neither asks, but where a browser wants a press of theirs first. An agent's read
// is an act that auto mode reviews, as it does a connection (`reach` in agent.js): where it is off or not sure, the person says.
import {quoted} from './agent.js';
const COPY_MOST = 4 << 20, encoder = new TextEncoder();

/** What is still being copied: who reads after it finds it there. A copy drops the one before that still waits, by `newest`. */
let last = Promise.resolve(), newest = new AbortController();
const refused = (error, what) => { throw new Error(error.name === 'NotAllowedError' ? `the browser did not let the page ${what} the clipboard` : error.message); };
/** Asks the person `text`, with `why`, for `hand`, who wants to `what` the clipboard. */
async function asks(hand, text, why, what, signal) {
  const yes = await hand.leave(text, why, undefined, {signal});
  if (!yes) throw new Error(yes === null ? `nobody answered whether ${hand.from ?? 'the agent'} may ${what} the clipboard` : `the person did not let ${hand.from ?? 'the agent'} ${what} the clipboard`);
}

async function copy(hand, text, signal) {
  const what = `${text.length} character${text.length === 1 ? '' : 's'}`;
  try { await navigator.clipboard.writeText(text); } catch (error) {
    if (error.name !== 'NotAllowedError') throw error;
    // Some browsers copy only after a press, and none does it for a page that is not in use. A program that wrote may have ended since.
    await asks(hand, `Let ${hand.from ?? 'the agent'} copy ${what} to your clipboard?`, 'This browser copies only after a press.', 'write to', signal);
    await navigator.clipboard.writeText(text).catch(error => refused(error, 'write to'));
  }
  hand.desk.did(hand, `copied ${what} to the clipboard`);
}

/** Copies what is written, by `hand`, once the file is closed, and then `say`s what failed. A program that is stopped with the file open copies nothing;
 *  a shell closes the one of its line `LINE > /dev/clipboard` also as that is stopped, and what came until then is copied. */
export function copies(hand, to, on, say) {
  const words = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}); let text = '', size = 0;
  on(bytes => {
    if ((size += bytes.length) > COPY_MOST) return to({why: 'the clipboard takes 4 MB at most'});
    try { text += words.decode(bytes, {stream: true}); to({done: true}); } catch { size = Infinity; to({why: 'the clipboard takes text alone'}); }
  }, stopped => {
    if (stopped || size > COPY_MOST) return;
    try { text += words.decode(); } catch { return say('/dev/clipboard: the clipboard takes text alone\n'); }
    newest.abort(); const {signal} = newest = new AbortController(), before = last;
    last = before.then(() => signal.aborted ? undefined : copy(hand, text, signal)).catch(error => { if (!signal.aborted) say(`/dev/clipboard: ${error.message}\n`); });
  });
  to({opened: true});
}

/** Gives the text of the clipboard to `hand`. */
export async function pastes(hand, to, on) {
  const over = new AbortController();
  on(() => {}, () => over.abort());
  // Whoever opens it goes on until it reads.
  to({opened: true});
  const signal = AbortSignal.any([hand.over.signal, over.signal]), text = `Let ${hand.from ?? 'the agent'} read your clipboard?`;
  try {
    await last;
    // What acts for an app or a line of the person's has a name.
    if (!hand.from) {
      const told = await hand.weighed('read the clipboard of the person', signal);
      if (told?.answer === 'no') throw new Error(`auto mode refused to let the agent read the clipboard: ${told.why}`);
      if (told?.answer !== 'yes') await asks(hand, text, `${told ? `Auto mode is not sure: ${quoted(told.why, 300)} ` : ''}It has what you copied last, here or in another program.`, 'read', signal);
    }
    const got = await navigator.clipboard.readText().catch(async error => {
      if (error.name !== 'NotAllowedError') throw error;
      await asks(hand, text, 'This browser lets a page read it only after a press.', 'read', signal);
      return navigator.clipboard.readText().catch(error => refused(error, 'read'));
    });
    if (got) to({bytes: encoder.encode(got)}); to({end: true});
  } catch (error) { to({why: error.message}); }
}
