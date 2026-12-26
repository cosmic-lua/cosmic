// The person's desktop.tl, an ordinary program that runs for as long as the desktop is open: it reads what happens (/dev/events, /dev/keys) and
// moves the windows (/dev/windows), or whatever else a program may do. It starts with the desktop, and again when it is saved.

/** The file, in the home directory. */
export const STARTUP = 'desktop.tl';
/** Of a line that is longer, the log has no more than this. */
const LINE_MOST = 2000;

/** Runs the file by `kernel`, with the rights that `hand()` gives, and tells `note` what it prints. `off()` says why it is left out now, if it is, and
 *  `begins()` is called before it runs. */
export function startup({kernel, hand, note, off, begins}) {
  let program = null, turn = 0;
  function stops() { turn++; program?.kill(); program = null; }
  async function starts() {
    stops();
    const mine = turn;
    if (!await kernel.bytes(STARTUP) || mine !== turn) return;
    const why = off();
    if (why) return note(`${STARTUP} does not run: ${why}`);
    await begins();
    if (mine !== turn || off()) return;
    const by = Object.assign(hand(), {from: STARTUP}), left = ['', ''], text = [new TextDecoder(), new TextDecoder()];
    const says = line => note(`${STARTUP}: ${line.slice(0, LINE_MOST)}`);
    const one = program = kernel.start([STARTUP], {agent: by, inside: true, env: {HOME: '/home/tab'}, out: (bytes, fd) => {
      const lines = (left[fd - 1] + text[fd - 1].decode(bytes, {stream: true})).split('\n');
      left[fd - 1] = lines.pop().slice(0, LINE_MOST); for (const line of lines) if (line.trim()) says(line);
    }});
    const status = await one.done;
    by.end(); for (const line of left) if (line.trim()) says(line);
    if (mine !== turn) return;
    program = null; if (status) says(`it ended with status ${status}. It starts again when you save it.`);
  }
  return {starts, stops,
    /** The file changed, by the program `from`: one that writes its own file goes on, or it would never come to rest. */
    changed(from) { if (!program || from !== program) starts().catch(error => note(`${STARTUP}: ${error.message}`)); }};
}
