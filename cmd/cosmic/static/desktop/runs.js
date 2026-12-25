// What a program of the page starts, by the streams that internal/cosmic/page_stream.tl tells of (`Pages.run`): `exec:<id>:<json>`
// starts one and gives its status, and `in:<id>`, `out:<id>` and `err:<id>` are its streams.

const encoder = new TextEncoder();

/** One that was started. `asks` notes that it asked for a key itself, and `stop` ends it. */
class Run {
  constructor() { Object.assign(this, {program: null, early: [], over: false, asked: false, to: {}, held: {out: [], err: []}, stop: () => {}}); }
  /** Takes the program that does the work, where it is one: it has the input from here on. */
  begun(program) {
    this.program = program; this.stop = () => program.kill();
    if (this.over) return program.kill();
    for (const bytes of this.early.splice(0)) program.input(bytes);
  }
  input(bytes) { if (this.program) this.program.input(bytes); else this.early.push(bytes); }
  /** Sends `message` to whoever reads `name`, `out` or `err`. */
  said(name, message) { if (this.to[name]) this.to[name](message); else this.held[name].push(message); }
  end() { this.over = true; this.stop(); }
}

export class Runs {
  /** `start({argv, cwd, env, tty}, run)` does what is asked, and gives its status. What a program starts by itself (kernel.js)
   *  has the directory and the environment of that program, whatever is asked. */
  constructor(start) { Object.assign(this, {start, all: new Map()}); }
  /** Answers a stream that the program opens: whether it is one of these. */
  serve(kind, rest, to, on) {
    if (kind === 'exec') {
      const cut = rest.indexOf(':'), id = rest.slice(0, cut), run = new Run();
      this.all.set(id, run);
      on(() => {}, () => { if (!run.over) run.end(); this.all.delete(id); });
      to({opened: true});
      this.start(JSON.parse(rest.slice(cut + 1)), run).then(status => {
        run.over = true;
        for (const name of ['out', 'err']) run.said(name, {end: true});
        // How much it read of its input, which one that was stopped does not say. Nor does one that asked for a key,
        // as what was typed before the question goes to nothing else.
        const read = run.program ? run.program.took : run.asked ? undefined : 0;
        to({bytes: encoder.encode(read === undefined ? String(status) : `${status} ${read}`)}); to({end: true});
      });
      return true;
    }
    const run = /^(in|out|err)$/.test(kind) && this.all.get(rest);
    if (!run) return false;
    to({opened: true});
    if (kind === 'in') on(bytes => run.input(bytes), () => run.input(new Uint8Array()));
    else { run.to[kind] = to; for (const message of run.held[kind].splice(0)) to(message); on(() => {}, () => { run.to[kind] = () => {}; }); }
    return true;
  }
  /** Ends all of them. */
  stop() { for (const run of this.all.values()) run.end(); this.all.clear(); }
}
