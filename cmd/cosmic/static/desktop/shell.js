// The page's side of a terminal's shell. The shell is `cosmic sh`, a program as any other: this starts it, tells it of
// Ctrl-C, and runs the programs it starts, some of which are windows of this page.
import {COSMIC} from './kernel.js';
import {reached} from './agent.js';
import {bare} from './terminal.js';
import {Verbs} from './verbs.js';

const encoder = new TextEncoder(), decoder = new TextDecoder();

/** `text`, the help of cmd/cosmic/tabos/story.tl, for a terminal of `columns`: where a line is too long for it, what a command does goes below the command. */
const help = (text, columns) => text.split('\n').every(line => line.length <= columns) ? text
  : text.replace(/^(\S.*?) {3,}(\S.*?)(?: {2,}\((.*)\))?$/gm, (_, command, does, more) => `${command}\n  ${does}${more ? `\n  (${more})` : ''}`);
const HERE = '/home/tab';
/** The commands that the shell leaves to this page, each with how it is used, as the shell's own say it. */
const USAGE = {
  comment: '[WORDS]... <FILE', cosmic: 'VERB', desk: 'CALL [NAME=VALUE]... | CALL JSON', edit: 'FILE[:LINE]', hint: '', install: '', mesg: '[y|n]',
  open: 'FILE[:LINE] | URL | agent | chat | files | guide | log | machines | pen | search | terminal', send: '[WINDOW]', tell: 'WINDOW WORDS...',
};
const PAGE = Object.keys(USAGE), usage = name => `usage: ${name} ${USAGE[name]}`.trim() + '\n';
/** Why a line is refused, whose usage follows it: status 2. */
const refused = why => Object.assign(new Error(why), {refused: true});

const HEAD_MOST = 16_000, TAIL_MOST = 8_000;
/** The text that goes into a command of the page, its start and its end where it is long, or null where the command was stopped. */
const taken = io => new Promise(done => {
  const text = new TextDecoder(), one = {took: 0, kill: () => done(null), input: bytes => {
    one.took += bytes.length;
    const more = tail + text.decode(bytes, {stream: bytes.length > 0}), room = HEAD_MOST - head.length;
    head += more.slice(0, room); long ||= more.length - room > TAIL_MOST; tail = more.slice(room).slice(-TAIL_MOST);
    // What is cut may be a part of a key, which nobody could tell.
    if (!bytes.length) done(long ? `${head.replace(/\S*$/, '')}\n…\n${tail.replace(/^[^\n]*\n?/, '')}` : head + tail);
  }};
  let head = '', tail = '', long = false;
  io.begun(one);
});
/** What `open` takes that is no file: a file of that name is opened by its path, ./files. */
const WINDOWS = new Set(['agent', 'chat', 'files', 'guide', 'log', 'machines', 'pen', 'search', 'terminal']);

export class Shell {
  /** `tab` is what the page does for it: windows, the tailnet, the lock; `agent` is the agent whose terminal it is, or null. */
  constructor(terminal, kernel, tab, agent = null) { Object.assign(this, {jobs: [], ends: null, terminal, kernel, tab, agent, verbs: new Verbs(terminal, kernel, tab, agent), asked: 0, answers: new Map(), prompted: true, over: false}); }

  /** Starts the shell, and another where it ends, until `stop`. `ended` is called between two. */
  async start(ended) {
    while (!this.over) {
      const began = Date.now(), {terminal} = this, columns = Math.max(20, Math.floor(terminal.node.clientWidth / terminal.wide()) - 2);
      this.opened = new Set();
      this.break = this.words = this.ends = null; this.jobs = []; this.prompted = false;
      const program = this.program = this.kernel.start(['sh', '-i'], {
        out: (bytes, fd) => terminal.print(bytes, ''), serve: (...stream) => this.serve(...stream), exec: (asked, run) => this.exec(asked, run), agent: this.agent, inside: !!this.agent,
        env: {COSMIC_SHELL_PAGE: (this.agent ? PAGE.filter(name => !/^(comment|hint|install|mesg|send)$/.test(name)) : PAGE).join(' '), COSMIC_SHELL_HELP: help(this.agent ? this.tab.help().replace(/^(hint|LINE \| comment|send) .*\n/gm, '') : this.tab.help(), columns), COLUMNS: String(columns), LINES: String(terminal.cells().rows), TERM: 'xterm-256color', WINDOWID: String(terminal.window), HOSTNAME: 'cosmic', USER: 'you', HOME: HERE},
      });
      terminal.attach(program);
      const late = setTimeout(() => { waits = terminal.wait('Loading cosmic, once…'); }, 1000);
      let waits;
      Promise.race([this.kernel.command.ready(), program.done]).catch(() => {}).then(() => { clearTimeout(late); waits?.remove(); });
      const status = await program.done;
      for (const answer of this.answers.values()) answer(null);
      this.answers.clear(); terminal.idle = false; terminal.attach(null);
      if (this.over) return;
      ended(status);
      // One that cannot start is not started for ever.
      if (status === 134 && Date.now() - began < 5000) { terminal.print('\ncosmic: sh: it does not start; load the page again\n', 'bad'); return; }
    }
  }
  stop() { this.over = true; this.program?.kill(); }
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
    if (/^(prompt|interrupt|complete|jobs)$/.test(kind)) { if (this.opened.has(kind)) return false; this.opened.add(kind); }
    if (kind === 'interrupt') { this.break = bytes => to({bytes}); to({opened: true}); on(() => {}, () => {}); return true; }
    // What runs beside its prompt, and a line that ends it all.
    if (kind === 'jobs') {
      const lines = new TextDecoder(); let text = '';
      this.ends = () => to({bytes: encoder.encode('\n')}); to({opened: true});
      on(bytes => { text += lines.decode(bytes, {stream: true}); for (let cut; (cut = text.indexOf('\n')) >= 0; text = text.slice(cut + 1)) { this.jobs = JSON.parse(text.slice(0, cut)); this.terminal.turns(); } }, () => {});
      return true;
    }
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
          if (mark === 'A') this.terminal.rest(parseInt(rest), / more(.?)$/.exec(rest)?.[1]); else if (mark === 'B') this.terminal.ready(); else this.terminal.runs(rest.replaceAll('\r', '\n').trim());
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
    return false;
  }

  /** Runs what the shell asks for: its status. */
  async exec({program, args: [, ...words], env, terminal: tty, policies}, run) {
    const name = program === COSMIC ? 'cosmic' : program.replace(/^\/bin\//, ''), cwd = env.PWD;
    // The page holds nothing that it does to a policy.
    if (policies.length) { run.said(2, encoder.encode(`${name}: the shell of a terminal starts nothing under a policy\n`)); return 126; }
    delete env.COSMIC_SHELL_PAGE; delete env.COSMIC_SHELL_HELP;
    const say = fd => data => { const bytes = typeof data === 'string' ? encoder.encode(data) : data; if (bytes.length) run.said(fd, bytes); };
    run.stop = () => this.verbs.stop?.();
    const io = {out: say(1), err: say(tty[1] && tty[2] ? 1 : 2), draws: tty[1] ? this.terminal.cells() : undefined, terminal: tty[0], cwd, env, asks: () => { run.asked = true; }, begun: program => run.begun(program)};
    if (name !== 'cosmic' && Object.hasOwn(USAGE, name) && words[0] === '--help') { io.out(usage(name)); return 0; }
    try { return await this.command(name, words, io, cwd) ?? 0; } catch (error) {
      // Ctrl-C, which needs no complaint.
      if (error.status === 130) return 130;
      io.err(`${name}: ${error.message}\n${error.refused ? usage(name) : ''}`);
      return error.refused ? 2 : 1;
    }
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
      case 'open': {
        if (!words[0]) throw refused('name a file, a site or a window');
        // An agent opens a window by its name, as `desk open` does.
        if (WINDOWS.has(words[0])) return void await tab.window(this.agent ? words[0] : words[0] === 'terminal' ? 'another' : words[0] === 'guide' && words[1] === 'home' ? 'home' : words[0]);
        const got = await tab.meant(words[0], cwd);
        if (got?.kind === 'folder') throw new Error(`${words[0]} is a folder`);
        if (got?.kind === 'command') throw new Error(`a rule of open.tl makes this line of it: ${got.to}`);
        // The person types where they go. A script of theirs asks, as any program does.
        if (!this.agent && (!got || (got.kind === 'site' && !got.ruled)) && !this.terminal.by_hand([name, ...words])) {
          const hand = tab.hand(), {desk} = hand, to = got?.to ?? words[0];
          try {
            if (got || !(desk.closed.has(to) || desk.windows().some(w => w.id === to))) {
              const url = URL.canParse(to) ? new URL(to) : null;
              if (!url || !/^https?:$/.test(url.protocol)) throw new Error(`there is no file ${to}; in a script a site begins with http:// or https://`);
              await this.verbs.held(hand.reach(...reached(url), {text: `Let a script open ${url.href} ?`}), () => hand.end());
            }
          } finally { hand.end(); }
        }
        return void await tab.open(!this.agent || !got || got.ruled ? words[0] : [got.to, got.line, got.column].filter(Boolean).join(':'), got);
      }
      case 'desk': {
        // What an agent may do at the desktop, for scripts too: `desk open what=files`, `desk app name=files`.
        const [what = '', ...rest] = words, args = rest[0]?.startsWith('{') ? JSON.parse(rest.join(' ')) : Object.fromEntries(rest.map(word => {
          const at = word.indexOf('='), value = word.slice(at + 1);
          if (at < 1) throw refused(`${word} is no NAME=VALUE`);
          try { return [word.slice(0, at), JSON.parse(value)]; } catch { return [word.slice(0, at), value]; }
        }));
        const hand = this.agent ?? tab.hand();
        if (!this.agent) hand.typed = true;
        try { io.out(JSON.stringify(await this.verbs.held(hand.act(what, args)), null, 2) + '\n'); } finally { if (!this.agent) hand.end(); }
        return;
      }
      case 'comment': {
        // What came in goes to the chat, with where it is from and the person's words.
        if (io.terminal) throw refused('give it text by a pipe or from a file');
        // A line in the background may be long gone from the prompt when its input ends.
        const line = this.terminal.ran_line, by_hand = this.terminal.by_hand([name, ...words]), text = await taken(io);
        if (text === null) return 130;
        if (!text.trim()) throw new Error('no input');
        return void await tab.comment({words: text, most: 8000, from: `what went into comment by ${line ? `the line \`${bare(line.replace(/\S{200,}/g, '…')).slice(0, 80)}\`` : 'a line of the shell'}`}, words.join(' '), this.terminal, by_hand);
      }
      case 'tell': {
        const [id, ...rest] = words, text = rest.join(' ');
        if (!id || !text.trim()) throw refused('name a window and what to say; `desk agents` lists the windows with an agent');
        if (this.agent) return void await this.agent.act('tell', {window: id, say: text});
        return void await tab.tells(id, text, this.terminal.whole_line([name, ...words]));
      }
      case 'send': {
        if (words.length > 1) throw refused('it takes one window; `tell` sends words');
        // What is sent is the person's word, so no script does it.
        if (!this.terminal.whole_line([name, ...words])) throw new Error('only a person sends notes, by a line of its own at the prompt');
        const count = await tab.sends(words[0]); io.out(`sent ${count} note${count === 1 ? '' : 's'}\n`); return;
      }
      case 'edit': {
        if (!words[0]) throw refused('name a file');
        const got = await tab.meant(words[0], cwd, false);
        return void await tab.edit(got?.kind === 'file' ? got.to : this.path(words[0], cwd), got);
      }
      case 'hint': { const said = await tab.hint(); io.out(said); this.terminal.advises(said); return; }
      case 'install': io.out(await tab.install() + '\n'); return;
      case 'mesg':
        if (words.length > 1 || !['y', 'n', undefined].includes(words[0])) throw refused('it takes y or n');
        if (words[0]) await tab.messages(words[0] === 'y'); else io.out(`is ${await tab.messages() ? 'y' : 'n'}\n`);
        return;
    }
    throw new Error('no such command; `help` lists them');
  }
}
