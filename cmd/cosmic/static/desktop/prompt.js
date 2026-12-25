// A talk with the agent at the prompt of a terminal: plain words go to it, and commands to the shell (internal/shell/whose.tl
// says which is which). What it says stands below the line that asked, as a part of the terminal, and not as a program's output.
import {Chat} from './chat.js';

const el = (name, className) => { const node = document.createElement(name); node.className = className; return node; };
/** What a talk weighs in the text that a terminal keeps, in characters. */
const COST = 4000;

export class Talk extends Chat {
  /** `on` says whether there is a key, so that words may go to the agent at all. */
  constructor(terminal, page) { super(document.createElement('div'), page, 0); Object.assign(this, {terminal, on: false}); terminal.talk = this; }
  near_end() { const {node} = this.terminal; return node.scrollHeight - node.scrollTop - node.clientHeight < 120; }
  add(node, before = null) {
    const end = this.near_end(), {halt, log} = this;
    before ??= halt.parentNode === log ? halt : null;
    (before?.parentNode ?? log).insertBefore(node, before); if (end) this.down();
    return node;
  }
  down() { this.terminal.down(); }
  end_in_sight() { if (this.near_end()) this.down(); }
  /** Begins a part of its own below what the terminal shows. */
  part(name = 'talk') { this.log = el('div', name); this.log.role = 'log'; this.terminal.add(this.log, COST); }
  /** Whether what it said is the last that the terminal shows, so that a word alone may answer it. */
  spoke() { return this.terminal.out.lastChild === this.log && !!this.log.querySelector('.theirs'); }
  /** Takes `line`, which stands above what follows where no turn runs. */
  async takes(line) {
    if (!this.works()) this.part('talk asked');
    this.coming = true;
    try { await this.say(line); } finally { this.coming = false; this.text.value = ''; }
  }
  /** Whether a turn runs, or is about to. */
  works() { return this.busy || this.coming === true; }
  /** Whether the terminal is to keep its part, whatever else it lets go. */
  holds() { return this.works() || !!this.question; }
  stop() { if (this.busy || !this.coming) return super.stop(); this.epoch++; this.coming = false; this.note('Stopped.'); }
  /** What is said by a card or by another agent has a part of its own, where something else came since. */
  say(text, page = false) {
    if (!this.works() && this.terminal.out.lastChild !== this.log) this.part();
    return super.say(text, page);
  }
  work() { super.work(); this.log.append(this.halt); }
  /** There is a key where words come here at all. One that went since is asked for at the prompt. */
  keyless() { this.on = false; this.note('There is no key for a model any more: cosmic key openrouter'); }
  /** What a program sees of it, or a page that is loaded again: the words, without what it did. */
  static words(node) { return [...node.children].filter(one => one.matches('.mine, .theirs, .aside') && !(node.classList.contains('asked') && one === node.firstChild)).map(one => one.innerText || one.textContent).join('\n') + '\n'; }
}
