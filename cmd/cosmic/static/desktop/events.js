// What happens on the desktop, for whoever waits for it: agents and programs, by the file /dev/events (windows.js).
//
//   opened, closed   a window: {window, title}
//   front            another window is the one in use: {window, title}
//   placed           a window that moved or has another size, once it rests: {window, x, y, width, height, by}, by the "person", a "program"
//                    or the "layout", which is the desktop itself. None where one window has the whole screen, as on a phone
//   resized          the desktop has another size, also as the keyboard of a phone comes and goes: {width, height}
//   key              a press of a key that a program asked for (keys.js): {key}, as "alt+h"
//   ended            a line of a terminal: {window, line, status}
//   file             a file that changed or went: {path}
//   agent            one that works, asks the person, is idle or over: {window, title, state, text?}
//   selection        other text is selected or lit in a window, whose file `selection` has it: {window}
export const KINDS = ['opened', 'closed', 'front', 'placed', 'resized', 'key', 'ended', 'file', 'agent', 'selection'];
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
  /** What came of `kinds` since `seen`, a count for each kind, which goes on; or, where nothing did, what comes in `ms`. */
  async next(kinds, seen, ms, signal) {
    const take = () => kinds.flatMap(kind => { const from = seen.get(kind) ?? 0, list = this.all.get(kind).filter(({n}) => n > from); if (list.length) seen.set(kind, list.at(-1).n); return list; }).sort((a, b) => a.n - b.n);
    const now = take();
    if (now.length || signal?.aborted) return now;
    await new Promise(done => {
      const wait = {kinds, done: () => { clearTimeout(late); this.waiting.delete(wait); signal?.removeEventListener('abort', wait.done); done(); }}, late = setTimeout(() => wait.done(), ms);
      this.waiting.add(wait); signal?.addEventListener('abort', wait.done, {once: true});
    });
    // Who gave up has heard nothing.
    if (signal?.aborted) return [];
    return take();
  }
}
