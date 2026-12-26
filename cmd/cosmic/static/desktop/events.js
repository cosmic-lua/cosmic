// What happens on the desktop, for whoever waits for it: agents (`wait`), the pages they drew (`cosmic.on`), programs.
//
//   opened, closed   a window: {window, title}
//   ended            a line of a terminal: {window, line, status}
//   file             a file that changed or went: {path}
//   agent            one that works, asks the person, is idle or over: {window, title, state, text?}
//   message          what a page sent: {window, title, json}
export const KINDS = ['opened', 'closed', 'ended', 'file', 'agent', 'message'];
/** How many of each kind are kept for who asks later: many files leave the others be. */
const KEPT = 200;

export class Events {
  constructor() { Object.assign(this, {count: 0, all: new Map(KINDS.map(kind => [kind, []])), waiting: new Set(), heard: null}); }
  tell(what, more) {
    const one = {n: ++this.count, what, ...more}, list = this.all.get(what);
    list.push(one); if (list.length > KEPT) list.shift();
    this.heard?.(one);
    for (const wait of [...this.waiting]) if (wait.kinds.includes(what)) wait.done();
  }
  /** Whether somebody waits for a `kind` now, to do something about it. */
  waits(kind) { return [...this.waiting].some(({kinds, looks}) => !looks && kinds.includes(kind)); }
  /** What came of `kinds` since `seen`, a count for each kind, which goes on; or, where nothing did, what comes in `ms`.
   *  Who only `looks` takes no message from the one it is for. */
  async next(kinds, seen, ms, signal, looks = false) {
    const take = () => kinds.flatMap(kind => { const from = seen.get(kind) ?? 0, list = this.all.get(kind).filter(({n}) => n > from); if (list.length) seen.set(kind, list.at(-1).n); return list; }).sort((a, b) => a.n - b.n);
    const now = take();
    if (now.length || signal?.aborted) return now;
    await new Promise(done => {
      const wait = {kinds, looks, done: () => { clearTimeout(late); this.waiting.delete(wait); signal?.removeEventListener('abort', wait.done); done(); }}, late = setTimeout(() => wait.done(), ms);
      this.waiting.add(wait); signal?.addEventListener('abort', wait.done, {once: true});
    });
    // Who gave up has heard nothing.
    if (signal?.aborted) return [];
    return take();
  }
}
