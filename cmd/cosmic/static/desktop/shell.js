// The page's side of a terminal's shell. The shell is `cosmic sh`, a program as any other: this starts it, tells it of
// Ctrl-C, and runs the programs it asks for (`exec:`), some of which are windows of this page.
import {Verbs} from './verbs.js';

const encoder = new TextEncoder(), decoder = new TextDecoder();

/** `text`, the help of cmd/cosmic/tabos/story.tl, for a terminal of `columns`: where a line is too long for it, what a command does goes below the command. */
const help = (text, columns) => text.split('\n').every(line => line.length <= columns) ? text
  : text.replace(/^(\S.*?) {3,}(\S.*?)(?: {2,}\((.*)\))?$/gm, (_, command, does, more) => `${command}\n  ${does}${more ? `\n  (${more})` : ''}`);
const HERE = '/home/tab';
/** The commands that the shell leaves to this page. */
const PAGE = ['cosmic', 'desk', 'edit', 'files', 'guide', 'hint', 'install', 'log', 'machines', 'mesg', 'open', 'repl', 'terminal'];

/** What `open` takes that is no file: a file of that name is opened by its path, ./files. */
/** A line that may leave something for a later one: a variable that is given what a command says, a function, what runs
 *  beside, a script or a file that is read into the shell. */
const LASTS = /\$\(|`|\(\s*\)|[^&>|]&(?![&>])|(^|[\r;&|({!]|(^|\s)(then|else|do|command|builtin|time))\s*\.\s|(^|[\s;&|(])(source|eval|exec|alias|trap|read|mapfile|readarray)(\s|$)/;
/** A line that may give a word a meaning, by which a later line does what it does not say. */
const MEANS = /\(\s*\)|(^|[\r;&|({!]|(^|\s)(then|else|do|command|builtin|time))\s*\.\s|(^|[\s;&|(])(function|source|eval|alias)(\s|$)/;
const WINDOWS = new Set(['agent', 'chat', 'files', 'guide', 'log', 'machines', 'terminal']);

export class Shell {
  /** `tab` is what the page does for it: windows, the tailnet, the lock; `agent` is the agent whose terminal it is, or null. */
  constructor(terminal, kernel, tab, agent = null) { Object.assign(this, {terminal, kernel, tab, agent, verbs: new Verbs(terminal, kernel, tab, agent, () => this.program?.does(), path => this.program && this.kernel.reads(this.program, path)), runs: new Map(), asked: 0, answers: new Map(), prompted: true, over: false}); }

  /** Starts the shell, and another where it ends, until `stop`. `ended` is called between two. */
  async start(ended) {
    while (!this.over) {
      const began = Date.now(), {terminal} = this, columns = Math.max(20, Math.floor(terminal.node.clientWidth / terminal.wide()) - 2);
      this.opened = new Set(); this.jobs = false;
      this.runs.clear(); this.break = this.words = null; this.prompted = false;
      const program = this.program = this.kernel.start(['sh', '-i'], {
        out: (bytes, fd) => terminal.print(bytes, ''), serve: (...stream) => this.serve(...stream), agent: this.agent, inside: !!this.agent,
        env: {COSMIC_SHELL_PAGE: (this.agent ? PAGE.filter(name => !/^(hint|install|mesg|terminal)$/.test(name)) : PAGE).join(' '), COSMIC_SHELL_HELP: help(this.agent ? this.tab.help().replace(/^hint.*\n/, '') : this.tab.help(), columns), COLUMNS: String(columns), LINES: String(terminal.cells().rows), TERM: 'xterm-256color', HOSTNAME: 'cosmic', USER: 'you', HOME: HERE,
          TZ: Intl.DateTimeFormat().resolvedOptions().timeZone ?? 'UTC'},
      });
      terminal.attach(program);
      const late = setTimeout(() => { waits = terminal.wait('Loading cosmic, once…'); }, 1000);
      let waits;
      Promise.race([this.kernel.command.ready(), program.done]).catch(() => {}).then(() => { clearTimeout(late); waits?.remove(); });
      const status = await program.done;
      for (const run of this.runs.values()) run.stop();
      for (const answer of this.answers.values()) answer(null);
      this.answers.clear(); terminal.idle = false; terminal.attach(null);
      if (this.over) return;
      ended(status);
      // One that cannot start is not started for ever.
      if (status === 134 && Date.now() - began < 5000) { terminal.print('\nThe shell does not start. Load the page again.\n', 'bad'); return; }
    }
  }
  stop() { this.over = true; this.program?.kill(); }
  /** Takes note of a line that the shell is to run: whether it may run what an agent wrote, or reads it. That is over with
   *  the line, but where it leaves something in this shell, or in a file that no other program sees (`beyond` in kernel.js), the shell stays so. */
  line(text) {
    const {program} = this;
    if (!program || this.agent) return;
    // A job of an earlier line, or of its script, may have read what an agent wrote, or read it later.
    const on = this.jobs && program.read, mixed = this.jobs && program.mixed; this.jobs = false;
    program.now = null; program.means ||= MEANS.test(text.replace(/'[^']*'|"(?:\\.|[^"\\])*"/g, '""')); program.lasts = program.means || LASTS.test(text);
    if (program.stays) return;
    program.mixed = mixed || (this.kernel.names(text) && 'now'); program.read = on || null; program.now = program.read; program.stays = !!program.mixed && program.lasts;
  }
  /** Ctrl-C. A shell that does not answer it is ended by the next. */
  interrupt() {
    const now = Date.now();
    if (this.prompted) { this.prompted = false; this.broke = now; }
    if (this.break && now - this.broke < 2000) this.break(encoder.encode('\x03')); else if (this.program) { this.terminal.print('The shell began again.\n', 'soft'); this.program?.kill(); }
  }
  /** How the word at the end of `line` may go on: `{from, words}`, or null. */
  complete(line) {
    return this.asks({line});
  }
  /** Whether `line` is words for an agent, and no command; `replies` where one spoke last. */
  async words_in(line, replies) { return (await this.asks({line, whose: true, replies}))?.agent === true; }
  asks(what) {
    if (!this.words) return null;
    const id = ++this.asked;
    this.words(encoder.encode(JSON.stringify({id, ...what}) + '\n'));
    return new Promise(done => { this.answers.set(id, done); });
  }

  /** Answers a stream that the shell opens: whether it is one of these. */
  serve(kind, rest, to, on) {
    // The shell opens these once, as it starts. A script that opens one later would speak for the shell.
    if (/^(prompt|interrupt|complete)$/.test(kind)) { if (this.opened.has(kind)) return false; this.opened.add(kind); }
    if (kind === 'interrupt') { this.break = bytes => to({bytes}); to({opened: true}); on(() => {}, () => {}); return true; }
    // All that was printed before this has been drawn once it is answered.
    if (kind === 'drawn') { on(() => { setTimeout(() => to({bytes: encoder.encode('\n')})); }, () => {}); to({opened: true}); return true; }
    // Where a prompt begins, with the status of the last line, that a line is waited for, and what is to run, which may have been
    // typed long before. The shell alone opens this: the marks of a prompt in what is printed may be any program's.
    if (kind === 'prompt') {
      const lines = new TextDecoder();
      let text = '';
      to({opened: true});
      on(bytes => {
        text += lines.decode(bytes, {stream: true});
        for (let cut; (cut = text.indexOf('\n')) >= 0;) {
          const mark = text[0], rest = text.slice(2, cut); text = text.slice(cut + 1);
          if (mark === 'A') this.terminal.rest(parseInt(rest), / more(.?)$/.exec(rest)?.[1]); else if (mark === 'B') this.terminal.ready(); else if (mark === 'J') this.jobs = true; else { this.terminal.runs(rest.replaceAll('\r', '\n').trim()); this.line(rest); }
        }
      }, () => {});
      return true;
    }
    if (kind === 'complete') {
      let text = '';
      this.words = bytes => to({bytes}); to({opened: true});
      on(bytes => {
        text += decoder.decode(bytes);
        for (let cut; (cut = text.indexOf('\n')) >= 0; text = text.slice(cut + 1)) { const answer = JSON.parse(text.slice(0, cut)); this.answers.get(answer.id)?.(answer); this.answers.delete(answer.id); }
      }, () => {});
      return true;
    }
    if (kind === 'exec') {
      const cut = rest.indexOf(':'), run = {early: [], ended: false, out: null, err: null, held: {out: [], err: []}, over: false, stop: () => { run.over = true; this.verbs.stop?.(); }};
      this.runs.set(rest.slice(0, cut), run);
      on(() => {}, () => { if (!run.over) run.stop(); this.runs.delete(rest.slice(0, cut)); });
      to({opened: true});
      this.exec(JSON.parse(rest.slice(cut + 1)), run).then(status => {
        run.over = true;
        for (const name of ['out', 'err']) this.said(run, name, {end: true});
        // How much it read of its input, which one that was stopped does not say. Nor does a verb of the page's: it may ask for a key,
        // and what was typed before the question goes to nothing else.
        const read = run.program ? run.program.took : run.name === 'cosmic' ? undefined : 0;
        to({bytes: encoder.encode(read === undefined ? String(status) : `${status} ${read}`)}); to({end: true});
      });
      return true;
    }
    if (!['in', 'out', 'err'].includes(kind) || !this.runs.has(rest)) return false;
    const run = this.runs.get(rest);
    to({opened: true});
    if (kind === 'in') {
      const give = bytes => run.program ? run.program.input(bytes) : run.early.push(bytes);
      on(give, () => give(new Uint8Array()));
    } else { run[kind] = to; for (const message of run.held[kind].splice(0)) to(message); on(() => {}, () => { run[kind] = () => {}; }); }
    return true;
  }
  said(run, name, message) { if (run[name]) run[name](message); else run.held[name].push(message); }

  /** Runs what the shell asks for: its status. */
  async exec({argv: [name, ...words], cwd, env, tty}, run) {
    run.name = name;
    delete env.COSMIC_SHELL_PAGE; delete env.COSMIC_SHELL_HELP;
    const say = name => data => { const bytes = typeof data === 'string' ? encoder.encode(data) : data; if (bytes.length) this.said(run, name, {bytes}); };
    const io = {out: say('out'), err: say(tty[1] && tty[2] ? 'out' : 'err'), draws: tty[1] ? this.terminal.cells() : undefined, terminal: tty[0], cwd, env, begun: program => {
      run.program = program; run.stop = () => { run.over = true; program.kill(); };
      for (const bytes of run.early.splice(0)) program.input(bytes);
    }};
    try { return await this.command(name, words, io, cwd) ?? 0; } catch (error) { io.err(`${name}: ${error.message}\n`); return 1; }
  }
  /** The name in this tab of the file `name`, as the shell in `cwd` sees it. */
  path(name, cwd) {
    const parts = [];
    for (const part of (name.startsWith('/') ? name : `${cwd}/${name}`).split('/')) if (part === '..') parts.pop(); else if (part && part !== '.') parts.push(part);
    const whole = '/' + parts.join('/');
    if (!whole.startsWith(HERE + '/')) throw new Error(`${name} is not among the files of this tab, which are in ${HERE}`);
    return whole.slice(HERE.length + 1);
  }
  async command(name, words, io, cwd) {
    const {tab} = this;
    // What the shell wrote before this is in the store first.
    await this.kernel.saving;
    switch (name) {
      case 'cosmic': return this.verbs.run(words, io);
      case 'repl': return this.verbs.run(['repl', ...words], io);
      case 'open': {
        if (!words[0]) throw new Error('open URL|FILE, or open chat|files|guide|log|machines|terminal');
        if (words[0] === 'chat' && /^\d+$/.test(words[1] ?? '')) return void tab.window('chat ' + words[1]);
        if (WINDOWS.has(words[0])) return void tab.window(words[0] === 'terminal' ? 'another' : words[0]);
        const files = await tab.files(), path = /^https?:/.test(words[0]) ? null : this.near(words[0], cwd), file = path !== null && files.some(file => file.path === path);
        if (!file && !this.agent) await this.kernel.wary(this.program, `open ${words[0].slice(0, 500)}`);
        return void await tab.open(file ? path : words[0]);
      }
      case 'desk': {
        // What an agent may do at the desktop, for scripts too: `desk look`, `desk open what=files`, `desk arrange '{"tile": [1, 2]}'`.
        const [what = 'look', ...rest] = words, args = rest[0]?.startsWith('{') ? JSON.parse(rest.join(' ')) : Object.fromEntries(rest.map(word => {
          const at = word.indexOf('='), value = word.slice(at + 1);
          if (at < 1) throw new Error('desk CALL NAME=VALUE…, or desk CALL JSON; desk look shows the windows');
          try { return [word.slice(0, at), JSON.parse(value)]; } catch { return [word.slice(0, at), value]; }
        }));
        if (typeof args.what === 'string' && what === 'wait') args.what = args.what.split(',');
        const hand = this.agent ?? tab.hand();
        // A line of the person's is their word, unless it may be an agent's.
        if (!this.agent) {
          hand.typed = !this.program?.does(); hand.from = hand.typed ? null : 'a script in a terminal'; hand.seen = this.seen ??= hand.seen;
          hand.allow = () => this.kernel.wary(this.program, 'write to an agent, which costs money', hand.over.signal);
        }
        try { io.out(JSON.stringify(await this.verbs.held(hand.act(what, args)), null, 2) + '\n'); } finally { if (!this.agent) hand.end(); }
        return;
      }
      case 'edit': if (!words[0]) throw new Error('edit FILE'); return void await tab.edit(this.path(words[0], cwd));
      case 'machines': case 'files': case 'log': tab.window(name); return;
      case 'guide': if (words.length > 1 || (words[0] ?? 'home') !== 'home') throw new Error('guide [home]'); tab.window(words[0] ? 'home' : name); return;
      case 'terminal': tab.window('another'); return;
      case 'hint': io.out(await tab.hint()); return;
      case 'install': io.out(await tab.install() + '\n'); return;
      case 'mesg':
        if (words.length > 1 || !['y', 'n', undefined].includes(words[0])) throw new Error('mesg y|n');
        if (words[0]) await tab.messages(words[0] === 'y'); else io.out(`is ${await tab.messages() ? 'y' : 'n'}\n`);
        return;
    }
    throw new Error('no such command; `help` lists them');
  }
  near(name, cwd) { try { return this.path(name, cwd); } catch { return null; } }
}
