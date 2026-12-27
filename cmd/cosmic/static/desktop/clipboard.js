// The clipboard of the person's computer as the file /dev/clipboard. What is written there is copied once the file is closed. It is outside of the
// desktop and may hold a password from elsewhere, so a read asks the person, each time and whoever reads: their press is also what a browser wants first.
const COPY_MOST = 4 << 20, encoder = new TextEncoder();

/** What is still being copied: who reads after it finds it there. */
let last = Promise.resolve();
const refused = (error, what) => new Error(error.name === 'NotAllowedError' ? `the browser did not let the page ${what} the clipboard` : error.message);

async function copy(hand, bytes) {
  const text = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true}).decode(bytes), what = `${text.length} character${text.length === 1 ? '' : 's'}`;
  try { await navigator.clipboard.writeText(text); } catch (error) {
    if (error.name !== 'NotAllowedError') throw error;
    // Some browsers copy only after a press, and none does it for a page that is not in use.
    // The program that wrote it may have ended, which is no reason to drop the question.
    if (!await hand.leave(`Let ${hand.from ?? 'the agent'} copy ${what} to your clipboard?`, 'This browser copies only after a press.', undefined, {signal: new AbortController().signal})) throw new Error('the person did not let it');
    await navigator.clipboard.writeText(text).catch(error => { throw refused(error, 'write to'); });
  }
  hand.desk.did(hand, `copied ${what} to the clipboard`);
}

/** Copies what is written, by `hand`, once the file is closed, and then `say`s what failed. */
export function copies(hand, to, on, say) {
  const parts = []; let size = 0;
  on(bytes => { if ((size += bytes.length) > COPY_MOST) return to({why: 'the clipboard takes 4 MB at most'}); parts.push(bytes); to({done: true}); }, () => {
    if (size > COPY_MOST) return;
    last = last.then(async () => copy(hand, await new Blob(parts).arrayBuffer())).catch(error => say(`/dev/clipboard: ${error instanceof TypeError ? 'it takes text alone' : error.message}\n`));
  });
  to({opened: true});
}

/** Gives the text of the clipboard, once the person said yes to `hand`. */
export async function pastes(hand, to, on) {
  const over = new AbortController(), who = hand.from ?? 'the agent';
  on(() => {}, () => over.abort());
  try {
    await last;
    const yes = await hand.leave(`Let ${who} read your clipboard?`, 'It has what you copied last, here or in another program, such as a password. A yes is for this once.', undefined, {signal: AbortSignal.any([hand.over.signal, over.signal])});
    if (!yes) throw new Error(yes === null ? `nobody answered whether ${who} may read the clipboard` : `the person did not let ${who} read the clipboard`);
    const text = await navigator.clipboard.readText().catch(error => { throw refused(error, 'read'); });
    to({opened: true}); if (text) to({bytes: encoder.encode(text)}); to({end: true});
  } catch (error) { to({why: error.message}); }
}
