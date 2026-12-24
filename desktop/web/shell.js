// The shell of a terminal window: words, quotes, `|`, `>`, `>>`, `<`, `;`, `&&`, a few commands of its own, and cosmic.
import {Verbs} from './verbs.js';

const encoder = new TextEncoder(), decoder = new TextDecoder();

const HELP = `cosmic              the command line of cosmic; \`cosmic help\` lists what it does
  cosmic repl               a prompt for Teal, checked as you type
  cosmic docs QUESTION      its documentation
  cosmic fetch URL          a site of your tailnet (http), or a public one that lets pages read it (https)
  cosmic agent ask TEXT     a model with cosmic as its tool; it needs the key below

and in this tab alone:
  cosmic tailscale up       make this tab a machine on your tailnet; down, status, ping NAME, serve on|off
  cosmic lock               encrypt this tab with a passkey; unlock takes the lock away
  cosmic key openrouter     keep an OpenRouter key for cosmic agent; --clear forgets it
  cosmic erase              erase the keys and the files of this tab

ls  cat FILE  rm FILE  mv FILE NEW  echo WORDS  clear
open URL|FILE       show a site of the tailnet, or a file, in a window
cosmic image FILE   show a picture here. Drop files on the desktop, or paste a picture, to keep them
edit FILE           write a file in a window
guide  files  machines  log  terminal    the windows
|  >  >>  <  ;  &&  work as in other shells. Ctrl-C stops a program, Ctrl-D ends its input.
A program works on a copy of the files, and what it changed is kept: of two at once on one file, the last holds.
`;

/** The commands `line` holds: a list of `{join, stages}`, each stage its words and where its input and output go. */
export function parse(line) {
  const words = [];
  let word = null, i = 0;
  const end = () => { if (word !== null) words.push({text: word}); word = null; };
  while (i < line.length) {
    const c = line[i];
    if (c === "'") {
      const close = line.indexOf("'", i + 1);
      if (close < 0) throw new Error("a ' has no end");
      word = (word ?? '') + line.slice(i + 1, close); i = close + 1;
    } else if (c === '"') {
      word ??= '';
      for (i++; line[i] !== '"'; i++) {
        if (i >= line.length) throw new Error('a " has no end');
        if (line[i] === '\\' && /["\\$`]/.test(line[i + 1] ?? '')) i++;
        word += line[i];
      }
      i++;
    } else if (c === '\\') { word = (word ?? '') + (line[i + 1] ?? ''); i += 2; }
    else if (/\s/.test(c)) { end(); i++; }
    else if (c === '#' && word === null) break;
    else if (/[|;<>&]/.test(c)) {
      end();
      const two = line.slice(i, i + 2), mark = two === '&&' || two === '>>' ? two : c;
      if (mark === '&' || two === '||') throw new Error(`this shell has no ${two === '||' ? two : mark}`);
      words.push({mark}); i += mark.length;
    } else { word = (word ?? '') + c; i++; }
  }
  end();
  const lists = [];
  let stage = {words: []}, list = {join: ';', stages: [stage]};
  for (let at = 0; at < words.length; at++) {
    const {text, mark} = words[at];
    if (text !== undefined) stage.words.push(text);
    else if (mark === '|') { if (!stage.words.length) throw new Error('nothing before |'); list.stages.push(stage = {words: []}); }
    else if (mark === ';' || mark === '&&') { lists.push(list); list = {join: mark, stages: [stage = {words: []}]}; }
    else {
      const file = words[++at]?.text;
      if (file === undefined) throw new Error(`${mark} needs a file`);
      if (mark === '<') stage.from = file; else { stage.to = file; stage.more = mark === '>>'; }
    }
  }
  lists.push(list);
  return lists.filter(({stages}) => stages.length > 1 || stages[0].words.length);
}

export class Shell {
  /** `tab` is what the page does for it: windows, the tailnet, the lock. */
  constructor(terminal, kernel, tab) { Object.assign(this, {terminal, tab, verbs: new Verbs(terminal, kernel, tab)}); }

  async run(line) {
    let status = 0;
    for (const {join, stages} of parse(line)) {
      if (join === '&&' && status !== 0) continue;
      let input = null;
      this.stopped = false;
      for (const [i, stage] of stages.entries()) {
        const last = i === stages.length - 1, parts = [];
        if (stage.from !== undefined) input = await this.read(stage.from);
        const quiet = !last || stage.to !== undefined;
        const io = {input, draws: quiet ? undefined : this.terminal.cells(), out: data => { const bytes = typeof data === 'string' ? encoder.encode(data) : data; if (quiet) parts.push(bytes); else this.terminal.print(bytes); },
          err: (data, kind = 'bad') => this.terminal.print(typeof data === 'string' ? encoder.encode(data) : data, kind)};
        try { status = stage.words.length ? await this.command(stage.words, io) ?? 0 : 0; } catch (error) { io.err(`${stage.words[0]}: ${error.message}\n`); status = 1; }
        if (this.stopped) return 130;
        input = new Uint8Array(await new Blob(parts).arrayBuffer());
        if (stage.to !== undefined) {
          const before = stage.more ? await this.read(stage.to).catch(() => new Uint8Array()) : new Uint8Array();
          await this.tab.write(stage.to, new Uint8Array(await new Blob([before, input]).arrayBuffer()));
          input = new Uint8Array();
        }
      }
    }
    return status;
  }
  /** Ends what runs now. */
  interrupt() { this.stopped = true; this.verbs.stop?.(); }
  path(name) { return name.replace(/^(\.\/|\/)+/, ''); }
  read(name) { return this.tab.read(this.path(name)); }
  async command([name, ...words], io) {
    const {tab} = this;
    switch (name) {
      case 'cosmic': return this.verbs.run(words, io);
      case 'help': io.out(HELP); return;
      case 'clear': this.terminal.clear(); return;
      case 'echo': io.out(words.join(' ') + '\n'); return;
      case 'ls': for (const {path, size} of await tab.files()) io.out(`${String(size).padStart(9)}  ${path}\n`); return;
      case 'cat': if (!words.length && io.input) io.out(io.input); for (const file of words) io.out(await this.read(file)); return;
      case 'rm': for (const file of words) await tab.remove(this.path(file)); return;
      case 'mv': {
        if (words.length !== 2) throw new Error('mv FILE NEW');
        const [from, to] = words.map(word => this.path(word));
        if (from !== to) { await tab.write(to, await tab.read(from)); await tab.remove(from); }
        return;
      }
      case 'open': if (!words[0]) throw new Error('open URL|FILE'); return void await tab.open(words[0]);
      case 'edit': if (!words[0]) throw new Error('edit FILE'); return void await tab.edit(this.path(words[0]));
      case 'machines': case 'files': case 'log': case 'guide': tab.window(name); return;
      case 'terminal': tab.window('another'); return;
      case 'repl': return this.verbs.run(['repl', ...words], io);
      case 'exit': this.terminal.close(); return;
    }
    if (/\.tl$/.test(name)) return this.verbs.run([name, ...words], io);
    throw new Error('no such command; `help` lists them');
  }
}
