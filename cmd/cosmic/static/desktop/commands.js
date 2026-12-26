// A command that the tab's own program does (cmd/cosmic/tabos/talk.tl), while it runs: it has the page do one thing at a time, and waits for it. A
// terminal (verbs.js), a window (questions.js) and the gate (app.js) each show in their own way what it says and asks. The rest is here, once.
import {to64} from './bytes.js';

/** What `work()` gives, unless `signal` ends it first, which does `undo` too. */
const until = (signal, work, undo) => new Promise((done, fail) => {
  const stop = () => { undo?.(); fail(new Error('stopped')); };
  if (signal.aborted) return fail(new Error('stopped'));
  signal.addEventListener('abort', stop, {once: true});
  Promise.resolve().then(work).then(done, fail).finally(() => signal.removeEventListener('abort', stop));
});

/** The commands of a desktop. `tab` is what the page does, `reach(url, signal)` asks whether this tab may go to a server, `leaves()` ends what belongs
 *  to a network, `answers(ask, work)` tells the tab's program what `work` gives, and `given()` is what it is told of the page. */
export function commands({cosmic, tab, reach, leaves, answers, given}) {
  const all = new Map();
  let count = 0;
  /** What each command may have the page do. `this` is the one that runs: its `signal`, `over`, a promise of its end, and what its place adds: `say`,
   *  `ask` and, where they are needed, `link`, `hush`, `login`, which shows where a machine is approved, and `terminal`. It may
   *  be told that a passkey was given, `passed`, and that nothing cuts the command off from now on, `holds`. */
  const PAGE = {
    state: () => ({locked: tab.locked(), offered: tab.unsealed()}),
    time: ({at}) => ({text: new Date(at).toLocaleString()}),
    async passkey({which}) {
      const {secret, title} = this.given = await until(this.signal, () => tab.passkey(which), tab.unask);
      this.passed?.();
      return {secret: to64(secret), title};
    },
    async lock() { await until(this.signal, () => tab.lock(), tab.unask); },
    async seal() { await tab.sealed_by(this.given); },
    unlock() { return until(this.signal, () => tab.unlock(), tab.unask); }, 'leave open': () => tab.leave_open(),
    async join(how) { await until(this.signal, () => tab.up({...how, login: url => this.login(url)}), () => tab.down().catch(() => {})); },
    async down() { await tab.down(); }, logout: () => tab.logout(),
    reach({url}) { return reach(url, this.signal); },
    async let({text, why}) {
      const hand = tab.hand();
      try { return {yes: !!await hand.leave(text, why, undefined, {signal: this.signal})}; } finally { hand.end(); }
    },
    runs() { return {runs: tab.runs(this.terminal)}; }, update() { return tab.update(this.terminal); },
    idle: () => tab.idle(), reload: () => tab.again(),
    // It ends the program that does the command, so the command waits for this.
    erase() { return this.last = tab.erase(); },
    // This desktop stands still until the command is over.
    replace() { this.holds?.(); return new Promise((done, fail) => { tab.still(() => { done(); return this.over; }).catch(fail); }); },
    async download() { return {saved: !!await tab.download()}; },
    async hosts() { return {hosts: await tab.hosts()}; }, 'forget hosts': () => tab.forget_hosts(),
    async auto({say}) { return {on: !!await tab.auto(say)}; },
    async desktops() { return {site: location.origin, desktops: await tab.desktops()}; },
  };
  /** What the program has the page do for the command `talk`. */
  function hears({ask, talk, what, with: args}) {
    answers(ask, async () => {
      // The network is another one already, also where nobody waits for the command any more.
      if (what === 'leave') { await leaves(); return {}; }
      const one = all.get(talk);
      if (!one) throw new Error('stopped');
      return await until(one.signal, () => one[what](args)) ?? {};
    });
  }
  /** Does the command `words`, whose place is `does`: its output. It fails as the command does, with the exit `status` and the complaint that a terminal shows, `said`. `signal` gives it up, and `more` goes with it. */
  async function command(words, does, {signal = new AbortController().signal, ...more} = {}) {
    let ends;
    const talk = ++count, one = {...PAGE, ...does, signal, over: new Promise(done => { ends = done; })};
    all.set(talk, one);
    try {
      const {text, err, why, status} = await until(signal, () => cosmic('command', {...more, ...given(), words, talk}), () => { if (words[0] === 'wireguard') cosmic('wireguard cancel').catch(() => {}); });
      if (status) throw Object.assign(new Error(why), {status, said: err});
      return text;
    } catch (error) {
      if (!one.last) throw error;
      await one.last.catch(({message}) => { throw Object.assign(new Error(message), {status: 5, said: `cosmic: ${words[0]}: ${message}\n`}); });
      return '';
    } finally { all.delete(talk); ends(); }
  }
  return {hears, command};
}
