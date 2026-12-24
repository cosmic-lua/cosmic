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

export class Verbs {
  /** `tab` is what the page does for it. `stop`, where there is one, ends what runs now. */
  constructor(terminal, kernel, tab) { Object.assign(this, {terminal, kernel, tab, stop: null}); }
  /** Waits for `promise`, or fails once Ctrl-C is pressed. */
  held(promise, undo) {
    return new Promise((done, fail) => {
      this.stop = () => { undo?.(); fail(new Error('stopped')); };
      promise.then(done, fail);
    }).finally(() => { this.stop = null; });
  }

  /** Runs `cosmic` with `words`: its status. `io.out` and `io.err` take text or bytes, `io.terminal` says whether it reads what
   *  is typed, `io.cwd` and `io.env` are what the shell gives it, and `io.begun` takes the program once it is started. */
  async run(words, io) {
    const {tab} = this, [verb, ...rest] = words;
    if (verb === 'tailscale' && ['up', 'down', 'logout', 'status', 'ping', 'serve'].includes(rest[0])) return this.tailscale(rest, io);
    if (verb === 'wireguard' && ['up', 'down', 'status'].includes(rest[0]) && !rest.includes('--help')) return this.wireguard(rest, io);
    if (verb === 'lock') { tab.busy(); io.out('Your browser asks twice: to make a passkey, then to use it.\n'); await tab.lock(); io.out('Locked. The keys and files of this tab are encrypted now, and your passkey opens them the next time you load the page.\n'); return; }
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
    if (verb === 'agent' && /^(ask|chat)$/.test(rest[0] ?? '') && !rest.some(word => word.startsWith('--sandbox'))) rest.splice(1, 0, '--sandbox', 'off');
    if (verb === 'agent' && rest[0] === 'chat' && io.terminal) io.err('A line is a prompt; /exit ends the conversation.\n', 'soft');
    this.terminal.named?.(['cosmic', ...words].join(' '));
    const program = this.kernel.start(verb === undefined ? [] : [verb, ...rest], {typed: true, draws: io.draws, env: {...io.env, PWD: io.cwd, ...(io.draws ? {} : {TERM: 'dumb'})}, out: (bytes, fd) => fd === 2 ? io.err(bytes) : io.out(bytes)});
    io.begun(program);
    const typed = verb === 'repl' && io.terminal;
    if (typed) this.terminal.hues.by(text => tab.colors(text, 'repl.tl'));
    let status;
    try { status = await program.done; } finally { if (typed) this.terminal.hues.by(null); }
    this.terminal.named?.('');
    await this.kernel.saving;
    return status;
  }

  async tailscale([verb, ...rest], io) {
    const {tab} = this;
    if (verb === 'up') {
      const [got, left] = options(rest, {hostname: '', 'login-server': '', 'auth-key': '', 'control-key': '', 'exit-node': ''});
      if (left.length) throw new Error('up takes options alone: --hostname, --login-server, --auth-key, --exit-node');
      const me = await this.held(tab.up({name: got.hostname, control: got['login-server'], key: got['control-key'], auth: got['auth-key'], exit: got['exit-node'],
        login: url => { io.out('To add this tab to your tailnet, sign in and approve it:\n\n  '); this.terminal.link(url); io.out('\n\nWaiting for the approval. Ctrl-C gives up.\n'); }}), () => tab.down().catch(() => {}));
      const {all} = await tab.wireguard('status');
      io.out(`This tab is ${me.dns.replace(/\.$/, '') || me.name}, ${me.address}.\n${got['exit-node'] && all ? `The WireGuard tunnel carries every site, so ${me.exit} carries none until \`cosmic wireguard down\`.\n` : got['exit-node'] ? `Every site is now reached through ${me.exit}, which sees each one you visit; an agent's programs, and \`git\` with a GitHub token, still use this browser. \`cosmic tailscale up --exit-node=\` ends that.\n` : ''}`);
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

  /** The tab's own WireGuard tunnel. A browser sends no UDP, so it goes through a relay, `cosmic wireguard relay` on a machine. */
  async wireguard([verb, ...rest], io) {
    const {tab} = this, tell = s => {
      const state = !s.wanted ? 'down' : s.up ? 'up' : `not up${s.why ? ': ' + s.why : ' yet'}`;
      io.out(s.kept ? `The tunnel is ${state}.\n` : 'This tab has no tunnel: `cosmic wireguard up FILE --relay=wss://…` makes one.\n');
      if (!s.up) return;
      io.out(`This tab is ${s.addresses}, by ${s.relay}\n`);
      for (const p of s.peers) io.out(`${p.key}  ${p.endpoint}  ${p.seen ? `last handshake ${new Date(p.seen).toLocaleTimeString()}` : 'no handshake yet'}  ${p.rx} bytes in, ${p.tx} out\n  takes ${p.allowed}\n`);
    };
    if (verb === 'up') {
      const [got, [file, ...more]] = options(rest, {relay: ''}), ask = {relay: got.relay};
      if (more.length) throw new Error('cosmic wireguard up [FILE] [--relay=wss://…]');
      if (got.relay !== undefined && !/^(wss:\/\/|ws:\/\/(127\.0\.0\.1|localhost)[:/])[^\s?#]+$/.test(got.relay)) throw new Error('--relay takes an address such as wss://relay.example.com/');
      if (file) {
        ask.config = await this.kernel.text(io.path(file));
        if (ask.config === undefined) throw new Error(`no such file: ${file}`);
      }
      if (got.relay) ask.token = (await this.held(this.terminal.ask("The relay's token: ", true))).trim();
      const s = await this.held(tab.wireguard('up', ask), () => tab.wireguard('cancel').catch(() => {})).catch(error => {
        // A browser tells a page nothing of why.
        throw new Error(/relay at/.test(error.message) ? `${error.message}\nThe relay's own lines say why. It has to run with --origin=${location.origin}, the token you gave, and the config's Endpoint.` : error.message);
      });
      tell(s);
      if (s.all) io.out("Its AllowedIPs take every address, so every site is now reached through it, and nothing goes another way while it is down. What goes to the companies of agents' models, what an agent's programs fetch, and `git` with a GitHub token still go by this browser. `cosmic wireguard down` ends that.\n");
      if (file) io.out(`The config is kept with this tab's keys, where no program reads it. ${file} still holds your private key, and every program and agent here can read that: rm ${file}\n`);
    } else if (verb === 'down') {
      const [got, left] = options(rest, {forget: false});
      if (left.length) throw new Error('cosmic wireguard down [--forget]');
      await tab.wireguard('down', {forget: !!got.forget});
      io.out(got.forget ? 'The tunnel is down, and its config and token are erased here.\n' : 'The tunnel is down. `cosmic wireguard up` brings it back.\n');
    } else tell(await tab.wireguard('status'));
  }

  /** Keeps the token that `git push` and `git pr` need, or forgets it. */
  async token(clear, io) {
    const {tab} = this;
    if (clear) { await tab.secret('github', ''); io.out('Forgotten.\n'); return; }
    io.out('Make a token for the repositories you choose, with "Contents" and "Pull requests", read and write:\n\n  '); this.terminal.link('https://github.com/settings/personal-access-tokens/new'); io.out('\n\n');
    const token = (await this.held(this.terminal.ask('GitHub token (github_pat_…): ', true))).trim();
    if (!/^(github_pat_|gh[pous]_)\w{20,250}$/.test(token)) throw new Error('that is no GitHub token');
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
    const key = (await this.held(this.terminal.ask(`${model.name} key (${model.begins}): `, true))).trim();
    if (!model.key.test(key)) throw new Error(`that is no ${model.name} key; make one at ${model.keys}`);
    await tab.secret(id, key);
    io.out(`Kept in this tab${tab.locked() ? ', encrypted under your passkey' : '; `cosmic lock` encrypts it'}. Programs here never see it: the page adds it to requests for ${new URL(model.origin).hostname}.\n`);
  }
}
