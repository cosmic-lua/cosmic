// What the word `cosmic` does in a terminal: a few verbs are the page's own work (the tailnet, the lock, the key), and every
// other is cosmic itself, a program of its own.
import {MODELS} from './kernel.js';

/** Options of a command of the tab: `--name value`, `--name=value` for those in `takes`, and the words left. */
function options(words, takes) {
  const got = {}, rest = [];
  for (let i = 0; i < words.length; i++) {
    const [, name, value] = /^--([\w-]+)(?:=(.*))?$/s.exec(words[i]) ?? [];
    if (!name) { rest.push(words[i]); continue; }
    if (!(name in takes)) throw new Error(`no such option: --${name}`);
    if (takes[name] === false) { got[name] = true; continue; }
    got[name] = value ?? words[++i];
    if (got[name] === undefined) throw new Error(`--${name} takes a value`);
  }
  return [got, rest];
}

const TOKEN = /^(github_pat_|gh[pous]_)\w{20,250}$/;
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

  /** Runs `cosmic` with `words`: its status. `io.out` and `io.err` take text or bytes, `io.terminal` says whether it reads what
   *  is typed, `io.cwd` and `io.env` are what the shell gives it, and `io.begun` takes the program once it is started. */
  async run(words, io) {
    const {tab} = this, [verb, ...rest] = words;
    if (this.agent && /^(tailscale|wireguard|lock|unlock|erase|key|agent)$/.test(verb ?? '')) throw new Error(`\`cosmic ${verb}\` is the person's to run, in a terminal of their own`);
    if (verb === 'tailscale' && ['up', 'down', 'logout', 'status', 'ping', 'serve'].includes(rest[0])) return this.tailscale(rest, io);
    if (verb === 'wireguard' && ['up', 'down', 'status'].includes(rest[0]) && !rest.includes('--help')) return this.wireguard(rest, io);
    if (verb === 'lock') { tab.busy(); io.out('Your browser asks twice: to make a passkey, then to use it.\n'); await this.held(tab.lock(), tab.unask); io.out('Locked. The keys and files of this tab are encrypted now, and your passkey opens them the next time you load the page.\n'); return; }
    if (verb === 'unlock') { await tab.unlock(); io.out('The lock is off: the keys and files are kept as they are.\n'); return; }
    if (verb === 'erase') {
      const sure = await this.held(this.terminal.ask('Erase the keys and files of this tab? Type yes: '));
      if (sure.trim() === 'yes') await tab.erase(); else io.out('Nothing was erased.\n');
      return;
    }
    // Here the page keeps the keys, as no program in the tab is to read one.
    if (verb === 'agent' && rest[0] === 'key') return this.key(rest.slice(1), io);
    if (verb === 'key') return this.key(rest, io);
    if (verb === 'agent' && /^(ask|chat|resume|rpc)$/.test(rest[0] ?? '') && !(await tab.hello()).models.length && !rest.includes('--help')) throw new Error('there is no key for a model yet: `cosmic key anthropic`, `cosmic key openai` or `cosmic key openrouter` keeps one');
    if (verb === 'repl' && io.terminal && !rest.includes('--prompt')) rest.unshift('--prompt');
    // An agent's sandbox here is the instance its snippets run in.
    if (verb === 'agent' && /^(ask|chat|resume|rpc)$/.test(rest[0] ?? '') && !rest.some(word => word.startsWith('--sandbox'))) rest.splice(1, 0, '--sandbox', 'off');
    if (verb === 'agent' && rest[0] === 'chat' && io.terminal) io.err('A line is a prompt; /exit ends the conversation.\n', 'soft');
    this.terminal.named?.(['cosmic', ...words].join(' '));
    const own = verb === 'agent' && /^(ask|chat|resume|rpc)$/.test(rest[0] ?? '') ? tab.agent(this.terminal) : null;
    const program = this.kernel.start(verb === undefined ? [] : [verb, ...rest], {agent: this.agent ?? own, inside: !!this.agent, typed: true, draws: io.draws, env: {...io.env, PWD: io.cwd, ...(io.draws ? {} : {TERM: 'dumb'})}, out: (bytes, fd) => fd === 2 ? io.err(bytes) : io.out(bytes)});
    io.begun(program); own?.begin(program);
    const typed = verb === 'repl' && io.terminal;
    if (typed) this.terminal.hues.by(text => tab.colors(text, 'repl.tl'));
    let status;
    try { status = await program.done; } finally { own?.end(); if (typed) this.terminal.hues.by(null); }
    this.terminal.named?.('');
    await this.kernel.saving;
    return status;
  }

  async tailscale([verb, ...rest], io) {
    const {tab} = this;
    if (verb === 'up') {
      const [got, left] = options(rest, {hostname: '', 'login-server': '', 'auth-key': '', 'control-key': '', 'exit-node': ''});
      if (left.length) throw new Error('up takes options alone: --hostname, --login-server, --auth-key, --exit-node');
      if (!(await tab.hello()).control) await this.quietly(() => this.seal(io));
      const me = await this.held(tab.up({name: got.hostname, control: got['login-server'], key: got['control-key'], auth: got['auth-key'], exit: got['exit-node'],
        login: url => { this.terminal.print('To add this tab to your tailnet, sign in and approve it:\n\n  '); this.terminal.link(url); this.terminal.print('\n\nWaiting for the approval. Ctrl-C gives up.\n'); }}), () => tab.down().catch(() => {}));
      const {tunnel} = await tab.hello();
      io.out(`This tab is ${me.dns.replace(/\.$/, '') || me.name}, ${me.address}.\n${got['exit-node'] && tunnel.all ? `The WireGuard tunnel carries every site, so ${me.exit} carries none until \`cosmic wireguard down\`.\n` : got['exit-node'] ? `Every site is now reached through ${me.exit}, which sees each one you visit; an agent's programs, and \`git\` with a GitHub token, still use this browser. \`cosmic tailscale up --exit-node=\` ends that.\n` : ''}`);
    } else if (verb === 'down') { await tab.down(); io.out('The tab is off the tailnet. `cosmic tailscale up` brings the same machine back.\n'); }
    else if (verb === 'logout') { await tab.logout(); io.out("The machine's key is erased here. Remove the machine from the tailnet's own list too.\n"); }
    else if (verb === 'status') {
      const me = await tab.status(), row = (address, name, user, os, state) => io.out(`${address.padEnd(16)} ${name.padEnd(24)} ${user.padEnd(24)} ${os.padEnd(8)} ${state}\n`);
      row(me.address, me.name, '', 'this tab', me.serving ? 'serves its files' : '');
      for (const p of me.peers) row(p.address, p.dns.split('.')[0] || p.name, p.user, p.os, (p.online ? 'online' : 'offline') + ({used: ', the exit node', offered: ', offers an exit node'}[p.exit] ?? ''));
      if (me.exit_why) io.out(`The exit node ${me.exit} carries nothing: ${me.exit_why}\n`);
    } else if (verb === 'ping') {
      if (rest.length !== 1) throw new Error('ping NAME');
      io.out(`${rest[0]} answered in ${(await this.held(tab.ping(rest[0]))).ms.toFixed(1)} ms\n`);
    } else {
      if (!/^(on|off)$/.test(rest.join(' '))) throw new Error('serve on|off: whether the tailnet sees the files of this tab');
      await tab.serve(rest[0] === 'on');
      if (rest[0] === 'on') io.out(`Your tailnet sees the files of this tab at http://${(await tab.status()).dns.replace(/\.$/, '')}/\n`);
    }
  }

  /** Does `work`, which asks for a key: what is typed ahead of the question is not shown, and goes to nothing else. */
  async quietly(work) { this.terminal.hush(true); try { return await work(); } finally { this.terminal.hush(false); } }
  /** The tab's own WireGuard tunnel, whose words the tab's own program reads and says. */
  async wireguard(words, io) {
    const {tab} = this, ask = {words, cwd: io.cwd};
    let got = await tab.wireguard(ask);
    if (got.asks) {
      await this.quietly(async () => {
        await this.seal(io);
        if (got.question) ask.token = (await this.held(this.terminal.ask(got.question, true))).trim();
      });
      got = await this.held(tab.wireguard({token: '', ...ask}), tab.cancel);
    }
    io.out(got.text);
  }

  /** Offers a passkey before the first secret is kept, so that it is written open only for whoever says so, once. `key` is the
   *  form of the key that is asked for next. */
  async seal(io, key) {
    // Drawn at once, as the questions are: what goes by the shell would come after them.
    const {tab} = this, say = text => this.terminal.print(text);
    if (!io.terminal) return;
    let ask = 'What you keep here can be sealed, so that only your passkey opens it. A lost passkey means lost files.\n\nEnter makes one, n goes on without: ', early = null;
    while (tab.unsealed()) {
      const said = (await this.held(this.terminal.ask(ask, true))).trim();
      if (/^no?$/i.test(said)) { await tab.leave_open(); say('`cosmic lock` does it later.\n\n'); break; }
      ask = 'Enter makes a passkey, n goes on without: ';
      // Anything else is no answer. A key that came already is for the next question.
      if (!/^(y|yes)?$/i.test(said)) { if (key?.test(said)) early = said; continue; }
      if (!tab.unsealed()) break;
      say('Your browser asks twice: to make a passkey, then to use it.\n');
      try { await this.held(tab.lock(), tab.unask); say('Sealed. Your passkey opens this tab the next time you load the page.\n\n'); } catch (error) { if (error.stopped) throw error; say(`It is not sealed: ${error.message}\n\n`); }
    }
    if (early !== null) this.terminal.queue.unshift(early);
  }
  /** Keeps the token that `git push` and `git pr` need, or forgets it. */
  async token(clear, io) {
    const {tab} = this;
    if (clear) { await tab.secret('github', ''); io.out('Forgotten.\n'); return; }
    const token = await this.quietly(async () => {
      await this.seal(io, TOKEN);
      this.terminal.print('Make a token for the repositories you choose, with "Contents" and "Pull requests", read and write:\n\n  '); this.terminal.link('https://github.com/settings/personal-access-tokens/new'); this.terminal.print('\n\n');
      return (await this.held(this.terminal.ask('GitHub token (github_pat_…): ', true))).trim();
    });
    if (!TOKEN.test(token)) throw new Error('that is no GitHub token');
    await tab.secret('github', token);
    io.out(`Kept in this tab${tab.locked() ? ', encrypted under your passkey' : '; `cosmic lock` encrypts it'}. Only git in your terminal uses it, scripts you run there too, and with GitHub alone. Programs and agents never see it.\n`);
  }
  async key(words, io) {
    const {tab} = this, [got, [id, ...more]] = options(words, {clear: false}), model = Object.hasOwn(MODELS, id ?? '') ? MODELS[id] : null;
    if (id === undefined && !got.clear) {
      const {models} = await tab.hello();
      for (const one of Object.keys(MODELS)) io.out(`${one}: ${models.includes(one) ? 'kept in this tab' : 'none'}\n`);
      io.out(`github: ${(await this.kernel.cosmic('secret', {name: 'github'})).value ? 'kept in this tab' : 'none'}\n`);
      return;
    }
    if (id === 'github' && !more.length) return this.token(got.clear, io);
    if (!model || more.length) throw new Error('cosmic key anthropic|openai|openrouter|github [--clear]; the key is asked for, so that no history holds it');
    if (got.clear) { await tab.secret(id, ''); io.out('Forgotten.\n'); return; }
    const key = await this.quietly(async () => { await this.seal(io, model.key); return (await this.held(this.terminal.ask(`${model.name} key (${model.begins}): `, true))).trim(); });
    if (!model.key.test(key)) throw new Error(`that is no ${model.name} key; make one at ${model.keys}`);
    await tab.secret(id, key);
    io.out(`Kept in this tab${tab.locked() ? ', encrypted under your passkey' : '; `cosmic lock` encrypts it'}. Programs here never see it: the page adds it to requests for ${new URL(model.origin).hostname}.\n`);
  }
}
