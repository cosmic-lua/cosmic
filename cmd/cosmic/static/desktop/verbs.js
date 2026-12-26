// What the word `cosmic` does in a terminal: a few verbs are the tab's own work, whose words its program reads and says
// (cmd/cosmic/tabos/commands.tl), the lock is the page's, and every other is cosmic itself, a program of its own.
import {plainly} from './agent.js';
import {to64} from './kernel.js';

/** The help of the verbs that only this page has. */
const OWN = {
  lock: `usage: cosmic lock

Locks the files and keys that this tab keeps. They are in this browser, on this computer, encrypted by a key that lies beside them.
Your browser makes a passkey, which seals that key and is asked for each time the page loads. A copy of the key that somebody took
before the lock still opens the files.
Without the passkey, nobody can open them again: not you, either.

\`cosmic unlock\` takes the lock off.
`,
  unlock: `usage: cosmic unlock

Takes the lock of \`cosmic lock\` off. The files and keys stay, and the page opens them with no passkey.
`,
  download: `usage: cosmic download

Saves this cosmic as one file, with your files, your keys and your windows sealed in it,
as long as the files are no more than 200 MB.
It runs on a Mac and on Linux. There, \`sh my-cosmic desktop\` goes on where you are now.
The page shows the key that opens it once: keep it in your password manager.

Whoever has the file and the key has all of it, and so do they with a copy of the file.

This tab goes on as it is, and the two do not follow each other.
Your tailnet sees the other one as a new machine, once you join there.
`,
  hosts: `usage: cosmic hosts [forget]
       cosmic hosts auto [on|off]

Lists the hosts that you let agents and apps reach. Where you are asked for one, a yes is for all of them.
Auto mode asks you less: a small model of the company whose key you gave reads what you asked the agent for and the code that it runs.
It lets a host by for that step alone, refuses it, or leaves it to you. It is on until \`cosmic hosts auto off\`. It never answers for a host that you said no to, and apps always ask you.
\`cosmic hosts forget\` takes every yes back, and so does another network. What is connected stays so.
\`plain\` stands before a host whose connection may not be encrypted.
`,
  erase: `usage: cosmic erase

Erases the files and keys that this tab keeps, after it has asked you.
A desktop that you stored stays in the store: \`cosmic store off\` deletes that.
`,
};

/** An agent asks no more after so many a no. */
const NOES_MOST = 8;
/** Of the tab's own work and the person's, each line that an agent may run: with why the person is asked first, or '' for one that only tells something. No
 *  pattern here takes a word that it does not name, so that what is asked is what runs, and none starts a program that starts another. */
const NAME = '[\\w@+:.\\/-]+', LINES = [
  ['status', ''], ['store', ''], ['agent model', ''], ['(status|update|store|feedback|lock|unlock|erase|download|wireguard|hosts|key|agent) (--help|-h)', ''],
  ['tailscale up', 'This tab then joins your tailnet, once you sign in where it is not known there. Where you chose an exit node before, all that it sends to the public goes by that again.'], [`tailscale up --exit-node=${NAME}`, 'This tab then joins your tailnet, and all that it sends to the public goes by that machine.'],
  ['tailscale down', 'It takes this tab off your tailnet.'], ['wireguard down', 'It ends the tunnel that this tab sends through.'],
  ['lock', 'The files and keys of this tab then open with a passkey alone.'], ['unlock', 'The files and keys of this tab then open with no passkey.'],
  ['update', 'It ends what runs in this tab, and loads the page anew.'], [`agent model (?!-)${NAME}`, 'It chooses the model that answers from now on, and so what that costs you.'], ['agent model --clear', 'It forgets which model you chose.'],
].map(([line, why]) => [new RegExp(`^(?:${line})$`), why]);
/** The rest of these is the person's: the hosts are where the network ends, a key or a code is typed there for all in the terminal to read, a loss is for good, a report is
 *  theirs to send, and an agent in there is one that nobody counts. */
const THEIRS = /^(tailscale|wireguard|lock|unlock|erase|download|hosts|store|feedback|key|agent|status|update)$/;

export class Verbs {
  /** `tab` is what the page does for it. `stop`, where there is one, ends what runs now. `agent` is the agent whose terminal it is. */
  constructor(terminal, kernel, tab, agent) { Object.assign(this, {terminal, kernel, tab, agent, stop: null}); }
  /** Waits for `promise`, or fails once Ctrl-C is pressed. */
  held(promise, undo) {
    return new Promise((done, fail) => {
      this.stop = () => { undo?.(); fail(Object.assign(new Error('stopped'), {stopped: true})); };
      promise.then(done, fail);
    }).finally(() => { this.stop = null; });
  }

  /** Whether `cosmic` with `words`, a line of this terminal's agent, runs as the person's own. It fails where no agent may run it, and asks the person
   *  first where they are to say. Any other line runs as the agent's. */
  async may(words) {
    const {agent} = this, [verb, what] = words[0] === 'help' && words.length === 2 && THEIRS.test(words[1]) ? [words[1], '--help'] : words, said = words.join(' ');
    if (!THEIRS.test(verb ?? '') || (verb === 'tailscale' && /^(status|whois|--help|-h)$/.test(what))) return false;
    const why = words.some(word => /\s/.test(word)) ? undefined : LINES.find(([line]) => line.test(said))?.[1];
    if (why === undefined) throw new Error(`\`cosmic ${plainly(said).slice(0, 80)}\` is the person's to run, in a terminal of their own: this one is an agent's`);
    if (!why) return true;
    const gone = new AbortController(), signal = AbortSignal.any([gone.signal, agent.over.signal]);
    const yes = agent.noes >= NOES_MOST ? false : await this.held(agent.asker.ask(`Let the agent run “cosmic ${said}”?`, why, {by: agent, signal}), () => gone.abort());
    if (yes === false) agent.noes++;
    if (!yes) throw new Error(`the person did not say yes to \`cosmic ${said}\`, and nothing was done`);
    return true;
  }

  /** Runs `cosmic` with `words`: its status. `io.out` and `io.err` take text or bytes, `io.terminal` says whether it reads what
   *  is typed, `io.cwd` and `io.env` are what the shell gives it, and `io.begun` takes the program once it is started. */
  async run(words, io) {
    const {tab} = this, [verb, ...rest] = words;
    if (this.agent && await this.may(words)) {
      // Of what the agent's shell has, it gets nothing: a variable could send a key elsewhere.
      const own = new Verbs(this.terminal, this.kernel, tab.own(), null);
      this.stop = () => own.stop?.();
      try { return await own.run(words, {...io, env: {HOME: '/home/tab'}}); } finally { this.stop = null; }
    }
    // Each of these may ask for a secret, also where it fails before it does.
    if (/^(key|lock|unlock|erase|wireguard|store|feedback)$/.test(verb ?? '') || rest.includes('key')) io.asks?.();
    // The page's own verbs are not in cosmic's help, and none of them takes a word: `cosmic lock --help` must not lock.
    const which = verb === 'help' && rest.length === 1 ? rest[0] : verb, about = Object.hasOwn(OWN, which ?? '') ? OWN[which] : null;
    if (about && (verb === 'help' || rest.includes('--help') || rest.includes('-h'))) { io.out(about); return; }
    if (verb === 'hosts' && rest.length === 1 && rest[0] === 'forget') { await tab.forget_hosts(); io.out('No agent and no app has your yes for a host any more.\n'); return; }
    if (verb === 'hosts' && rest[0] === 'auto' && rest[1] === 'on' && !this.terminal.by_hand(['hosts', ...rest])) throw new Error('no script turns auto mode on: type `cosmic hosts auto on` yourself');
    if (verb === 'hosts' && rest[0] === 'auto' && (rest.length === 1 || (rest.length === 2 && /^(on|off)$/.test(rest[1])))) {
      io.out(await tab.auto(rest[1]) ? 'Auto mode is on: it answers for an agent that wants to reach a host, and asks you where it is not sure.\n' : 'Auto mode is off: you are asked for each host.\n'); return;
    }
    if (verb === 'hosts' && !rest.length) { io.out((await tab.hosts()).map(name => name + '\n').join('') || 'You let no agent and no app reach a host yet.\n'); return; }
    if (about && rest.length) throw new Error(`cosmic ${verb} takes no such words, and nothing was done; \`cosmic help ${verb}\` says what it does`);
    if (/^(store|feedback)$/.test(which ?? '')) return this.stored(verb === 'help' ? [which, '--help'] : words, io);
    if (verb === 'tailscale' && ['up', 'down', 'logout', 'serve'].includes(rest[0])) return this.asked(words, io);
    if (verb === 'wireguard' && ['up', 'down', 'status'].includes(rest[0]) && !rest.includes('--help') && !rest.includes('-h')) return this.asked(words, io);
    if (/^(status|update)$/.test(verb ?? '')) return this.asked(words, io);
    if (verb === 'help' && /^(status|update)$/.test(which)) return this.asked([which, '--help'], io);
    if (verb === 'lock') { io.out('Your browser asks twice: to make a passkey, then to use it. Ctrl-C goes on without.\n'); await this.held(tab.lock(), tab.unask); io.out('Locked. Your passkey opens the keys and files of this tab the next time you load the page.\n'); return; }
    if (verb === 'unlock') { await tab.unlock(); io.out('The lock is off: the page opens the keys and files with no passkey.\n'); return; }
    if (verb === 'download') {
      io.out('One moment: this puts your desktop in a file.\n');
      io.out(await tab.download() ? 'Saved. Where you want to go on: sh my-cosmic desktop\n' : 'The file was not saved.\n');
      return;
    }
    if (verb === 'erase') {
      const sure = await this.held(this.terminal.ask('Erase the keys and files of this tab? Type yes: '));
      if (sure.trim() === 'yes') await tab.erase(); else io.out('Nothing was erased.\n');
      return;
    }
    // Here the page keeps the keys, as no program in the tab is to read one.
    if (verb === 'agent' && rest[0] === 'key') return this.asked(rest, io);
    if (verb === 'key') return this.asked(words, io);
    const works = verb === 'agent' && /^(ask|chat|resume|rpc)$/.test(rest[0] ?? '');
    if (works && !(await tab.hello()).models.length && !rest.includes('--help')) throw new Error('there is no key for a model yet: `cosmic key anthropic`, `cosmic key openai` or `cosmic key openrouter` keeps one');
    if (verb === 'repl' && io.terminal && !rest.includes('--prompt')) rest.unshift('--prompt');
    // Auto mode believes what the person wrote: what a script says, or a file that is read in, is not that.
    const by_person = works && io.terminal && this.terminal.by_hand(words);
    // An agent's sandbox here is the instance its snippets run in.
    if (works && !rest.some(word => word.startsWith('--sandbox'))) rest.splice(1, 0, '--sandbox', 'off');
    if (verb === 'agent' && rest[0] === 'chat' && io.terminal) io.err('A line is a prompt; /exit ends the conversation.\n');
    this.terminal.named?.(['cosmic', ...words].join(' '));
    // The window of the chat has the same sessions, and one program at a time has a session.
    const goes_on = verb === 'agent' && (rest[0] === 'resume' || rest.some(word => /^--(continue|session)(=|$)/.test(word)));
    const usual = '/home/tab/.local/share', given = new URL(io.env.XDG_DATA_HOME || (io.env.HOME ?? '/home/tab') + '/.local/share', 'file:///').pathname.replace(/\/+/g, '/').replace(/(.)\/$/, '$1');
    let sessions = given;
    // One program at a time writes the sessions: where another does, a new one has its own.
    if ((goes_on || works) && tab.talking?.(given)) {
      if (goes_on || given !== usual || this.agent) throw new Error('an agent works on these sessions already, in a chat or in another terminal: stop it first');
      sessions = tab.beside(); io.err(`Another agent works, so this session is kept apart: XDG_DATA_HOME=${sessions} cosmic agent resume\n`);
    }
    const own = works ? tab.agent(this.terminal) : null;
    if (own) Object.assign(own, {by_person, sessions, goes_on, chats: goes_on || rest[0] === 'chat'});
    const program = this.kernel.start(verb === undefined ? [] : [verb, ...rest], {agent: this.agent ?? own, inside: !!this.agent, typed: true, draws: io.draws, terminal: io.terminal, env: {...io.env, ...(sessions === given ? {} : {XDG_DATA_HOME: sessions}), PWD: io.cwd, ...(io.draws ? {} : {TERM: 'dumb'})}, out: (bytes, fd) => fd === 2 ? io.err(bytes) : io.out(bytes)});
    io.begun(program); own?.begin(program);
    const typed = verb === 'repl' && io.terminal;
    if (typed) this.terminal.hues.by(text => tab.colors(text, 'repl.tl'));
    let status;
    try { status = await program.done; } finally { own?.end(); if (typed) this.terminal.hues.by(null); }
    this.terminal.named?.('');
    await this.kernel.saving;
    if (status === 0 && verb === 'agent' && rest[0] === 'model' && rest[1] && rest[1] !== '--json') tab.chosen(rest[1] === '--clear' ? null : rest[1]);
    return status;
  }

  /** A command that the tab's program reads: what it asks the page to do first, and then what it says. */
  async asked(words, io) {
    const {tab, terminal} = this, runs = /^(status|update)$/.test(words[0]) ? tab.runs(terminal) : [], ask = {words, cwd: io.cwd, runs}, held = more => this.held(tab.command({...ask, locked: tab.locked(), ...more}), words[0] === 'wireguard' ? tab.cancel : undefined);
    let got = await held({});
    // Said at once, as the page keeps what the terminal shows.
    if (got.update) {
      terminal.print(got.text);
      if (got.question && (await this.held(terminal.ask(got.question))).trim() !== 'yes') { io.out('Nothing was changed.\n'); return; }
      // What began since is told too.
      const told = [...runs];
      if (tab.runs(terminal).some(now => { const at = told.findIndex(one => one.window === now.window && one.runs === now.runs); return at < 0 || !told.splice(at, 1); })) return this.asked(words, io);
      return tab.update(terminal);
    }
    if (got.seal) io.asks?.();
    if (got.seal) await this.quietly(async () => {
      await this.seal(io, got.begins);
      if (!got.question) return;
      if (got.link) { terminal.print(got.before); terminal.link(got.link); terminal.print('\n\n'); }
      ask.typed = (await this.held(terminal.ask(got.question, true))).trim();
    });
    if (got.join) await this.held(tab.up({...got.join, login: url => { terminal.print('To add this tab to your tailnet, sign in and approve it:\n\n  '); terminal.link(url); terminal.print('\n\nWaiting for the approval. Ctrl-C gives up.\n'); }}), () => tab.down().catch(() => {}));
    if (got.ends) await tab[got.ends](); else if (got.seal || got.join) got = await held({again: true});
    io.out(got.text);
  }

  /** `cosmic store` and `cosmic feedback`: the tab's program says what it needs, one thing at a time, and this gets it. */
  async stored(words, io) {
    const {tab, terminal} = this, given = {words, cwd: io.cwd, browser: navigator.userAgent};
    for (let passkey; ;) {
      // To open another desktop is not cut off half way.
      const work = tab.store(given), got = await (words[0] === 'store' && words[1] === 'open' && given.typed ? work : this.held(work)), text = got.at !== undefined ? got.text.replace('{at}', () => new Date(got.at).toLocaleString()) : got.text;
      if (!got.passkey && !got.question && !got.seal) { io.out(text); if (got.reload) tab.again(); return; }
      if (text) terminal.print(text);
      given.held = got.held;
      if (got.passkey) { passkey = await this.held(tab.passkey(got.passkey), tab.unask); given.secret = to64(passkey.secret); }
      if (got.seal) await tab.sealed_by(passkey);
      // Words are typed in sight, and several lines of them are one answer.
      if (got.question && got.words) given.typed = (await this.held(terminal.ask(got.question, false, true))).trim();
      else if (got.question) await this.quietly(async () => { given.typed = (await this.held(terminal.ask(got.question, got.hidden))).trim(); });
    }
  }

  /** Does `work`, which asks for a key: what is typed ahead of the question is not shown, and goes to nothing else. */
  async quietly(work) { this.terminal.hush(true); try { return await work(); } finally { this.terminal.hush(false); } }
  /** Offers a passkey before the first secret is kept, so that it is written open only for whoever says so, once. `begins` is
   *  how the key does that is asked for next, if one is. */
  async seal(io, begins) {
    // Drawn at once, as the questions are: what goes by the shell would come after them.
    const {tab} = this, say = text => this.terminal.print(text);
    if (!io.terminal) return;
    let ask = 'What you keep here can be sealed, so that only your passkey opens it. A lost passkey means lost files.\n\nEnter makes one, n goes on without: ', early = null;
    while (tab.unsealed()) {
      const said = (await this.held(this.terminal.ask(ask, true))).trim();
      if (/^no?$/i.test(said)) { await tab.leave_open(); say('`cosmic lock` does it later.\n\n'); break; }
      ask = 'Enter makes a passkey, n goes on without: ';
      // Anything else is no answer. A key that came already is for the next question.
      if (!/^(y|yes)?$/i.test(said)) { if (begins && /^\S{12,}$/.test(said) && said.startsWith(begins)) early = said; continue; }
      if (!tab.unsealed()) break;
      say('Your browser asks twice: to make a passkey, then to use it.\n');
      try { await this.held(tab.lock(), tab.unask); say('Sealed. Your passkey opens this tab the next time you load the page.\n\n'); } catch (error) { if (error.stopped) throw error; say(`${tab.locked() ? 'Look at this' : 'It is not sealed'}: ${error.message}\n\n`); }
    }
    if (early !== null) this.terminal.queue.unshift(early);
  }
}
