// The person's desktop.tl, an ordinary program that runs for as long as the desktop is open: it reads what happens (/dev/events, /dev/keys) and
// moves the windows (/dev/windows), or whatever else a program may do. It starts with the desktop, and again when it is saved.

/** The file, in the home directory. */
export const STARTUP = 'desktop.tl';
/** Of a line that is longer, the log has no more than this. */
const LINE_MOST = 2000;
/** How a program ends that the checker refuses. */
const REFUSED = 4;

/** Runs the file by `kernel`, with the rights that `hand()` gives, and tells `note` what it prints. `off()` says why it is left out now, if it is, and
 *  `begins()` is called before it runs. */
export function startup({kernel, hand, note, off, begins}) {
  // `program` is the one that runs, and `next` one that the checker has not let run yet.
  let program = null, next = null, turn = 0;
  function stops() { turn++; next?.kill(); program?.kill(); program = next = null; }
  const says = line => note(`${STARTUP}: ${line.slice(0, LINE_MOST)}`);
  async function starts() {
    const mine = ++turn, bytes = await kernel.bytes(STARTUP);
    if (mine !== turn) return;
    if (!bytes) return stops();
    const why = off();
    if (why) { stops(); return note(`${STARTUP} does not run: ${why}`); }
    await begins();
    if (mine !== turn || off()) return;
    next?.kill();
    const by = Object.assign(hand(), {from: STARTUP}), left = ['', ''], text = [new TextDecoder(), new TextDecoder()];
    /** It runs, so the one before ends, before this one is given a key or an event. */
    const runs = () => { if (next !== one) return; next = null; program?.kill(); program = one; };
    const one = next = kernel.start([STARTUP], {agent: by, inside: true, env: {HOME: '/home/tab'}, opens: runs, out: (bytes, fd) => {
      if (fd === 1) runs();
      const lines = (left[fd - 1] + text[fd - 1].decode(bytes, {stream: true})).split('\n');
      left[fd - 1] = lines.pop().slice(0, LINE_MOST); for (const line of lines) if (line.trim()) says(line);
    }});
    const status = await one.done;
    by.end(); for (const line of left) if (line.trim()) says(line);
    if (next === one && status === REFUSED && program) { next = null; return says('this version does not run, and the one before goes on'); }
    runs();
    if (program !== one) return;
    program = null; if (status) says(`it ended with status ${status}. It starts again when you save it.`);
  }
  return {starts, stops,
    /** The file changed, by the program `from`: one that writes its own file goes on, or it would never come to rest. */
    changed(from) { if (!from || (from !== program && from !== next)) starts().catch(error => note(`${STARTUP}: ${error.message}`)); }};
}
