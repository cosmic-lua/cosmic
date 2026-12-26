// The talk of a window, as /dev/windows/ID/session gives it: a line of JSON for each message, as `cosmic agent show --json` prints it.
// Whoever reads gets those that are there, then each as it comes, until the talk is read anew, as after a terminal went on with it.
const encoder = new TextEncoder();
/** Leaves out the bytes of a picture or a file, which a reader of lines has no use for. */
function slim(name, value) { return name === 'data' && this.type === 'base64' ? '' : value; }

export class Session {
  constructor() { this.lines = []; this.readers = new Set(); }
  /** Adds what the program says of a message or of a clear. */
  add({past, ...event}) {
    const line = JSON.stringify(event, slim) + '\n', bytes = encoder.encode(line);
    this.lines.push(line);
    for (const {to} of this.readers) to({bytes});
  }
  /** Begins again with nothing: who read the lines before has read all of them. */
  anew() { if (this.lines.length) this.ends(); this.lines = []; }
  /** Ends for all who read. */
  ends() { for (const one of this.readers) one.to({end: true}); this.readers.clear(); }
  /** Gives all lines, and then each that comes, to `to` until `on` says that it is closed. */
  read(to, on) {
    const one = {to};
    on(() => {}, () => this.readers.delete(one));
    to({opened: true});
    if (this.lines.length) to({bytes: encoder.encode(this.lines.join(''))});
    this.readers.add(one);
  }
}
