// The clipboard of the person's computer as the file /dev/clipboard. What is written there is copied once the file is closed: that asks nobody where the
// browser lets the page, as no word of it goes anywhere until the person pastes it. It is outside of the desktop and may hold a password from elsewhere,
// so who reads it needs their word. A line of theirs in a terminal is that word. For an agent, auto mode may give it, for that once, and an app or
// desktop.tl asks once. Where a browser wants a press before a page reads, the person is asked for that.
import {quoted} from './agent.js';
const COPY_MOST = 4 << 20, encoder = new TextEncoder();

/** What is still being copied: who reads after it finds it there. A copy drops the one before that still waits, by `newest`. */
let last = Promise.resolve(), newest = new AbortController();
const refused = (error, what) => { throw new Error(error.name === 'NotAllowedError' ? `the browser did not let the page ${what} the clipboard` : error.message); };
/** Asks the person `text`, with `why`, for `hand`, who wants to `what` the clipboard. */
async function asks(hand, text, why, what, signal) {
  const yes = await hand.leave(text, why, undefined, {signal});
  if (yes === false && !hand.from && what === 'read') hand.said.set('clipboard', false);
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

/** Resolves where the person lets `hand` read, or a yes of theirs or of auto mode's stands for it: whether they pressed for it now. */
async function lets(hand, signal) {
  const {from, by_line, page, desk} = hand, text = `Let ${from ?? 'the agent'} read your clipboard?`, may = 'It has what you copied last, here or in another program, such as a password.';
  if (by_line) return false;
  if (!from) {
    // A no of theirs holds until they write again, whatever auto mode says.
    if (hand.said.has('clipboard')) throw new Error('the person did not let the agent read the clipboard');
    const told = await hand.weighed("read the clipboard of the person's computer, which may hold a password", signal, true);
    if (signal.aborted) throw new Error('stopped');
    if (told?.answer === 'yes') return false;
    if (told?.answer === 'no') throw new Error(`auto mode refused to let the agent read the clipboard: ${told.why}`);
    await asks(hand, text, `${told ? `Auto mode is not sure: ${quoted(told.why, 300)} ` : ''}${may} A yes is for this once.`, 'read', signal);
    return true;
  }
  // An app names itself as it likes, but not its file.
  const {hosts} = desk, name = `clipboard ${page?.file ?? from}`, {listened} = hosts;
  if (listened.has(name)) return false;
  await asks(hand, text, `${may} A yes is for this program, until an agent changes a program or the page is loaded again.`, 'read', AbortSignal.any([signal, hosts.over.signal]));
  listened.add(name); return true;
}

/** Gives the text of the clipboard to `hand`. */
export async function pastes(hand, to, on) {
  const over = new AbortController(), signal = AbortSignal.any([hand.over.signal, over.signal]);
  on(() => {}, () => over.abort());
  // Whoever opens it goes on until it reads.
  to({opened: true});
  try {
    await last; const pressed = await lets(hand, signal);
    const text = await navigator.clipboard.readText().catch(async error => {
      if (pressed || error.name !== 'NotAllowedError') return refused(error, 'read');
      await asks(hand, `Let ${hand.from ?? 'the agent'} read your clipboard?`, 'This browser lets a page read it only after a press.', 'read', signal);
      return navigator.clipboard.readText().catch(error => refused(error, 'read'));
    });
    if (text) to({bytes: encoder.encode(text)}); to({end: true});
  } catch (error) { to({why: error.message}); }
}
