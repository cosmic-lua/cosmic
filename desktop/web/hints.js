// What a terminal says at its start, and a few words that come later, each once, when they are of use.

export const MOTD = 'A small machine, somewhere in the dark.\n\nType help.\n\n';

/** Said right after a line that ended well: `[name, the line, what is said, when it is of use]`. */
const NEXT = [
  ['files', /^ls\b/, 'Some of these run: cosmic sky.tl', now => now.files.has('sky.tl')],
  ['window', /^cosmic sky\.tl$/, 'You can look at it: open sky.svg'],
  ['listen', /^cosmic (agent )?key (anthropic|openai|openrouter)$/, 'It is listening now: cosmic agent ask "what can you see?"'],
  ['cloned', /^(cosmic )?git clone\b/, 'It is yours to change. cd goes in, and git diff shows what you did.'],
  ['committed', /^(cosmic )?git commit\b/, 'Only this tab has that. To send it: cosmic key github, then git pr'],
  ['sends', /^cosmic key github$/, 'Your git can send now: git push, or git pr'],
  ['machines', /^cosmic tailscale up/, 'There they are: machines'],
];
/**
 * Said to all terminals after a while in which nothing happens, in this order: `[name, what is said, the line, what
 * counts as done before, when it is of use]`. A line is here only if it works as written, on a first visit too.
 */
const LATER = [
  ['lock', 'This machine keeps a secret of yours now. Your passkey can close the door.', 'cosmic lock', /^cosmic lock/, now => !now.locked && (now.router || now.up)],
  ['help', 'You are not the first to ask.', 'cosmic help', /^(cosmic )?help/],
  ['edit', 'One of these files draws the sky. Change a star.', 'edit sky.tl', /^edit /, now => now.files.has('sky.tl')],
  ['repl', 'It talks back.', 'cosmic repl', /^(cosmic )?repl/],
  ['guide', 'There is a path, if you want one.', 'guide', /^guide/],
  ['check', 'Some mistakes never get to run.', 'cosmic check oops.tl', /\boops\.tl/, now => now.files.has('oops.tl')],
  ['agent', 'There is someone who can write this for you. They need a key.', 'cosmic key openrouter', /^cosmic (agent )?key (?!github)/, now => !now.router],
  ['terminal', 'One terminal is rarely enough.', 'terminal', /^terminal/],
  ['sql', 'A file can be a database.', 'cosmic sql "SELECT name, magnitude FROM stars ORDER BY magnitude LIMIT 5" stars.csv', /^cosmic sql/, now => now.files.has('stars.csv')],
  ['git', 'What others wrote can live here, too. You can send it back changed.', 'git clone https://github.com/octocat/Hello-World', /^(cosmic )?git\b/],
  ['tailnet', 'There are other machines out here. Some are yours.', 'cosmic tailscale up', /^cosmic tailscale/, now => !now.up],
  ['serve', 'They can see you, too, if you let them.', 'cosmic tailscale serve on', /^cosmic tailscale serve/, now => now.up],
  ['notes', 'A program can keep one, too.', 'cosmic notes.tl Look up tonight; cosmic sql "SELECT * FROM note" notes.db', /\bnotes\.tl/, now => now.files.has('notes.tl')],
  ['install', 'This place can have a window of its own, and stay when the network goes.', 'install', /^install$/, now => now.offered],
  ['sky', 'The sky goes higher than this window shows.', 'install', /^$/, now => now.barred],
  ['docs', 'Everything is written down somewhere.', 'cosmic docs "read a csv file"', /^cosmic docs/],
  ['stay', 'What you leave here is still here tomorrow. Anyone at this keyboard can read it, though.', 'cosmic lock', /^cosmic lock/, now => !now.locked],
];
const MINUTE = 60_000;

export class Hints {
  /** `seen` holds the names of those said or done before; `mute` is one of them where none may come any more. `next` names those that come first. */
  constructor(seen, next = [], now = Date.now()) { Object.assign(this, {seen, later: [...next.map(name => LATER.find(one => one[0] === name)), ...LATER.filter(one => !next.includes(one[0]))], touched: now, said: now, count: 0}); }
  /** What follows `line`, or ''; and what the line did needs no words later. */
  after(line, now) {
    for (const [name, , , done] of LATER) if (done.test(line)) this.seen.add(name);
    const found = !this.seen.has('mute') && NEXT.find(([name, what, , when]) => !this.seen.has(name) && what.test(line) && (!when || when(now)));
    if (!found) return '';
    this.seen.add(found[0]);
    return found[2] + '\n';
  }
  /** Whether it is time for a message: the hands have rested for 20 s, and each message waits longer than the last. */
  due(now = Date.now()) { return !this.seen.has('mute') && now - this.touched > MINUTE / 3 && now - this.said > Math.min(this.count + 1, 8) * MINUTE; }
  /** The next message, as `wall` writes it, or ''. `now` has `router`, `up`, `locked`, `offered`, `barred`, and the names of the `files`. */
  message(now) {
    const found = this.later.find(([name, , , , when]) => !this.seen.has(name) && (!when || when(now)));
    if (!found) return '';
    const [name, words, line] = found, time = new Date().toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'});
    this.seen.add(name); this.said = Date.now();
    if (name === 'lock') this.seen.add('stay');
    return `\nBroadcast message from cosmic (somewhere) (${time}):\n\n${words}\n\n    ${line}\n\n${this.count++ ? '' : '(mesg n, and it is quiet here)\n\n'}`;
  }
}
