// What the word `cosmic` does in a terminal: some verbs are done by the tab's own program, which talks with the person here (commands.js), and every
// other is cosmic itself, a program of its own.

/** The commands that the tab's own program does (cmd/cosmic/page_only.tl and tabos/verbs.tl), as it has the keys, which no program in the tab is to read. */
const TAB = /^(desktop (status|update|lock|unlock|list|erase|download|hosts|store|feedback)|agent key|tailscale (up|down|logout|serve)|wireguard (up|down|status))$/;

export class Verbs {
  /** `tab` is what the page does for it. `stop`, where there is one, ends what runs now. `agent` is the agent whose terminal it is. */
  constructor(terminal, kernel, tab, agent) { Object.assign(this, {terminal, kernel, tab, agent, stop: null}); }
  /** Waits for `promise`, or fails once Ctrl-C is pressed. */
  held(promise, undo) {
    return new Promise((done, fail) => {
      this.stop = () => { undo?.(); fail(Object.assign(new Error('stopped'), {status: 130})); };
      promise.then(done, fail);
    }).finally(() => { this.stop = null; });
  }

  /** Runs `cosmic` with `words`: its status. `io.out` and `io.err` take text or bytes, `io.terminal` says whether it reads what
   *  is typed, `io.cwd` and `io.env` are what the shell gives it, and `io.begun` takes the program once it is started. */
  async run(words, io) {
    const {tab} = this, [verb, ...rest] = words;
    // Each of these may ask for a secret, also where it fails before it does.
    if (verb === 'wireguard' || (verb === 'desktop' && /^(lock|unlock|erase|store|feedback)$/.test(rest[0] ?? '')) || rest.includes('key')) io.asks?.();
    // A line may hold a key where a command should stand, which the tab's own program does not tell again.
    const first = rest[0] ?? '', helps = word => /^(--help|-h)$/.test(word);
    const keyed = (verb === 'tailscale' && ((/^[^a-z]/.test(first) && !helps(first)) || rest.some(word => /^-+auth-?key/.test(word))))
      || (/^(tailscale|agent)$/.test(verb ?? '') && /tskey-|^sk-|^gh[a-z]_|^github_pat_/.test(first));
    // The help of a command is that of every cosmic.
    if (keyed || (TAB.test(`${verb} ${first}`) && !rest.some(helps))) return this.talks(words, io);
    const works = verb === 'agent' && /^(ask|chat|resume|rpc)$/.test(rest[0] ?? '');
    if (works && !(await tab.hello()).models.length && !rest.includes('--help')) { io.err('cosmic: agent: there is no key for a model: cosmic agent key keeps one\n'); return 5; }
    if (verb === 'repl' && io.terminal && !rest.includes('--prompt')) rest.unshift('--prompt');
    // Auto mode believes what the person wrote: what a script says, or a file that is read in, is not that.
    const by_person = works && !this.agent && io.terminal && this.terminal.by_hand(words);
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
      if (goes_on || given !== usual) { io.err('cosmic: agent: another agent works on these sessions, in a chat or a terminal; stop it first\n'); return 5; }
      sessions = tab.beside(); io.err(`Another agent works, so this session is kept apart: XDG_DATA_HOME=${sessions} cosmic agent resume\n`);
    }
    const own = works && !this.agent ? tab.agent(this.terminal) : null;
    if (own) Object.assign(own, {by_person, sessions, goes_on, chats: goes_on || rest[0] === 'chat'});
    const program = this.kernel.start(verb === undefined ? [] : [verb, ...rest], {agent: this.agent ?? own, inside: !!this.agent, typed: true, draws: io.draws, terminal: io.terminal, hides: io.terminal ? on => this.terminal.hides(on) : undefined, env: {...io.env, ...(sessions === given ? {} : {XDG_DATA_HOME: sessions}), PWD: io.cwd, ...(io.draws ? {} : {TERM: 'dumb'})}, out: (bytes, fd) => fd === 2 ? io.err(bytes) : io.out(bytes)});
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

  /** Has the tab's own program do `words`, and shows here what it says and asks: its status. */
  async talks(words, io) {
    const {tab, terminal} = this, over = new AbortController();
    let hushed = false;
    // What is typed ahead of a question is not shown, and goes to nothing else.
    const hush = on => { hushed = on; if (on) io.asks?.(); terminal.hush(on); }, say = text => terminal.print(text);
    const place = {
      terminal, say: ({text}) => say(text), warn: ({text}) => io.err(text), link: ({url}) => terminal.link(url), hush: ({on}) => hush(on), holds: () => { this.stop = null; },
      state: () => ({locked: tab.locked(), offered: io.terminal && tab.unsealed()}),
      // Words are typed in sight, and several lines of them are one answer.
      async ask({question, hidden, by_hand, words}) {
        if (!hidden && !by_hand) return {typed: await terminal.ask(question, false, words)};
        const was = hushed; hush(true);
        try { return {typed: await terminal.ask(question, hidden)}; } finally { hush(was); }
      },
      login(url) { say('To add this tab to your tailnet, sign in and approve it:\n\n  '); terminal.link(url); say('\n\nWaiting for the approval. Ctrl-C gives up.\n'); },
    };
    try {
      io.out(await this.held(tab.command(words, place, {signal: over.signal, cwd: io.cwd, by_hand: !this.agent && terminal.by_hand(words)}), () => over.abort()));
      return 0;
    } catch (error) {
      if (!error.status) throw error;
      if (error.said) io.err(error.said);
      return error.status;
    } finally { if (hushed) hush(false); }
  }
}
