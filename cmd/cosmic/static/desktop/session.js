// The talk of a window, as /dev/windows/ID/session gives it: a line of JSON for each message, as `cosmic agent show --json` prints it.
// Whoever reads gets those that are there, then each as it comes, until the talk is read anew, as after a terminal went on with it.
//
// The window that shows it gets more: what else happens in the talk (`tells` in chat.js), and the words as they come.

/** Leaves out the bytes of a picture or a file, which a reader of lines has no use for. */
function slim(name, value) { return name === 'data' && this.type === 'base64' ? '' : value; }
const SAID = ['message', 'clear'];

export class Session {
  constructor() { this.lines = []; this.readers = new Set(); }
  /** Adds what the program says of a message or of a clear, or another event of the talk. */
  add({past, ...event}) {
    const one = {line: JSON.stringify(event, slim) + '\n', said: SAID.includes(event.type)};
    // The words as they come stand in the message after them.
    if (event.type !== 'delta') this.lines.push(one);
    for (const {gives, all} of this.readers) if (all || one.said) gives(one.line);
  }
  /** The lines of the messages. */
  messages() { return this.lines.filter(({said}) => said).map(({line}) => line); }
  /** Begins again with nothing. Who reads the messages alone has read all of them. */
  anew() { if (this.lines.some(({said}) => said)) this.ends(({all}) => !all); this.lines = []; }
  /** Ends for all who read, or for those that `which` picks. */
  ends(which = () => true) { for (const one of [...this.readers].filter(which)) { this.readers.delete(one); one.over(); } }
  /** Gives the lines, and then each that comes, to `gives`, and calls `over` where they end: the messages, or `all`. Returns what stops that. */
  read(gives, over, all = false) {
    const one = {gives, over, all}, there = this.lines.filter(({said}) => all || said).map(({line}) => line).join('');
    if (there) gives(there);
    this.readers.add(one);
    return () => this.readers.delete(one);
  }
}
